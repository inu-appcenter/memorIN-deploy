#!/usr/bin/env bash
# 운영 서버 배포 스크립트. GitHub Actions의 배포 job이 SSH로 이 스크립트만 실행한다.
#
# 설치(서버, 한 번): README '자동 배포 > 서버 준비'를 따른다.
#   install -m 700 scripts/server-deploy.sh ~/bin/memorin-deploy.sh
# 저장소 안의 이 파일을 직접 실행하지 않고 복사본을 쓴다. 저장소가 바뀌어도 서버에서 실행되는 코드는
# 사람이 다시 설치할 때만 바뀌게 하려는 것이다.
#
# 공개 저장소라 Actions 로그는 누구나 본다. 화면에는 단계와 결과만 내고, 자세한 내용은
# 서버의 ~/memorin-deploy.log에만 남긴다.
set -euo pipefail

DEPLOY_DIR="${MEMORIN_DEPLOY_DIR:-$HOME/memorIN-deploy}"
BACKUP_DIR="${MEMORIN_BACKUP_DIR:-$HOME/memorin-backups}"
LOG="$HOME/memorin-deploy.log"
HEALTH_TIMEOUT=240
DRAIN_TIMEOUT=60

# 백업 덤프와 로그에는 개인정보가 들어가므로 이 둘만 본인만 읽게 만든다.
# umask를 스크립트 전체에 걸면 아래 git merge가 갱신하는 저장소 파일도 600이 되어,
# postgres 컨테이너(postgres 계정)가 infra/postgres/postgresql.conf를 읽지 못하고 기동에 실패한다.
(umask 077 && touch "$LOG") && chmod 600 "$LOG"

say() { printf '%s %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG"; }
die() { say "실패: $*"; exit 1; }

exec 9>"$HOME/.memorin-deploy.lock"
flock -n 9 || die "다른 배포가 진행 중"

# SSH로 넘어온 명령은 "deploy <커밋 해시>"만 받는다(authorized_keys의 command=가 이 스크립트를 강제한다).
read -r action expected <<<"${SSH_ORIGINAL_COMMAND:-deploy}"
[ "$action" = "deploy" ] || die "알 수 없는 명령"
if [ -n "${expected:-}" ] && [[ ! "$expected" =~ ^[0-9a-f]{40}$ ]]; then die "커밋 해시 형식 오류"; fi

cd "$DEPLOY_DIR" || die "배포 디렉터리 없음"

# backend는 자리가 두 개(backend-blue, backend-green)이고 평소에는 하나만 떠 있다.
# 두 자리를 모두 다루려고 profile을 켜 둔다. 그래서 아래 up에는 띄울 서비스 이름을 반드시 적는다
# (이름 없이 up을 하면 backend 두 개가 함께 뜬다).
export COMPOSE_PROFILES=blue,green
ACTIVE_DIR=infra/gateway/active
ACTIVE_CONF="$ACTIVE_DIR/backend.conf"

running() { [ -n "$(docker compose ps -q --status running "$1" 2>>"$LOG")" ]; }

# backend가 요청을 받을 준비가 될 때까지 기다린다. DB 연결까지 확인하는 /api/health를 컨테이너 안에서 부른다.
wait_backend() {
  local svc=$1 deadline=$((SECONDS + HEALTH_TIMEOUT)) id
  id=$(docker compose ps -aq "$svc")
  until docker compose exec -T "$svc" curl -fsS -m 5 http://localhost:8080/api/health </dev/null >>"$LOG" 2>&1; do
    # 켜지자마자 죽어 재시작을 반복하면 끝까지 기다리지 않고 실패로 본다.
    [ "$(docker inspect -f '{{.RestartCount}}' "$id" 2>/dev/null || echo 0)" -lt 3 ] || return 1
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 2
  done
}

# gateway의 nginx worker 프로세스 번호. grep 자신이 걸리지 않게 [w]로 적는다.
gateway_workers() {
  docker compose exec -T gateway sh -c 'grep -la "nginx: [w]orker" /proc/[0-9]*/cmdline 2>/dev/null | cut -d/ -f3' </dev/null || true
}

# gateway가 요청을 보낼 곳을 바꾼다. 떠 있지 않으면(첫 전환) 파일만 만든다.
point_gateway_to() {
  local old_workers pid deadline
  [ -f "$ACTIVE_CONF" ] && cp -p "$ACTIVE_CONF" "$ACTIVE_CONF.bak"
  printf 'set $backend_origin http://%s:8080;\n' "$1" >"$ACTIVE_CONF.tmp"
  mv "$ACTIVE_CONF.tmp" "$ACTIVE_CONF"
  running gateway || return 0
  old_workers=$(gateway_workers)
  if ! docker compose exec -T gateway sh -c 'nginx -t && nginx -s reload' </dev/null >>"$LOG" 2>&1; then
    [ -f "$ACTIVE_CONF.bak" ] && mv "$ACTIVE_CONF.bak" "$ACTIVE_CONF"
    return 1
  fi
  # reload하면 새 worker가 새 요청을 받고, 옛 worker는 처리하던 요청만 마치고 끝난다.
  # 옛 worker가 모두 끝나야 이전 backend로 가는 요청이 없다.
  deadline=$((SECONDS + DRAIN_TIMEOUT))
  for pid in $old_workers; do
    while docker compose exec -T gateway test -d "/proc/$pid" </dev/null; do
      [ "$SECONDS" -lt "$deadline" ] || { say "처리 중인 요청이 ${DRAIN_TIMEOUT}초 안에 끝나지 않음(계속 진행)"; return 0; }
      sleep 1
    done
  done
}
say "배포 시작"

# 1. 저장소를 main으로 맞춘다. 서버에서 손으로 고친 추적 파일이 있으면 멈춘다.
[ -z "$(git status --porcelain --untracked-files=no)" ] || die "서버 저장소에 로컬 수정이 있음(git status 확인)"
git fetch -q origin main >>"$LOG" 2>&1 || die "git fetch 실패"
git merge -q --ff-only origin/main >>"$LOG" 2>&1 || die "main으로 fast-forward 불가"
if [ -n "${expected:-}" ]; then
  git merge-base --is-ancestor "$expected" HEAD 2>/dev/null || die "요청한 커밋이 서버 저장소에 없음"
fi
say "저장소: $(git rev-parse --short HEAD)"

# 2. release.env를 읽어 검사하고 .env의 태그 줄에 반영한다.
#    .env에 반영해 두어야 사람이 손으로 docker compose를 실행해도 같은 버전이 뜬다.
declare -A tags
for key in BACKEND_TAG FRONTEND_TAG; do
  val=$(grep -E "^${key}=" release.env | tail -1 | cut -d= -f2- || true)
  [[ "$val" =~ ^sha-[0-9a-f]{40}$ ]] || die "release.env의 $key 형식 오류"
  tags[$key]=$val
done
cp -p .env "$HOME/.memorin-env.bak"
for key in BACKEND_TAG FRONTEND_TAG; do
  if grep -qE "^${key}=" .env; then
    sed -i -E "s|^${key}=.*|${key}=${tags[$key]}|" .env
  else
    printf '%s=%s\n' "$key" "${tags[$key]}" >>.env
  fi
done
say "버전: backend ${tags[BACKEND_TAG]:4:7}, frontend ${tags[FRONTEND_TAG]:4:7}"

docker compose config -q >>"$LOG" 2>&1 || { cp -p "$HOME/.memorin-env.bak" .env; die "compose 설정 검사 실패(.env 원복함)"; }

# 3. 배포 직전 DB 백업. backend가 기동하면서 Flyway 마이그레이션을 적용하므로 되돌릴 지점을 남긴다.
mkdir -p "$BACKUP_DIR" && chmod 700 "$BACKUP_DIR"
pg_user=$(grep -E '^POSTGRES_USER=' .env | cut -d= -f2- || true); pg_db=$(grep -E '^POSTGRES_DB=' .env | cut -d= -f2- || true)
dump="$BACKUP_DIR/pre-deploy-$(date +%Y%m%d-%H%M%S).dump"
if (umask 077 && docker compose exec -T postgres pg_dump -U "${pg_user:-memorin_user}" -Fc "${pg_db:-memorin_db}" >"$dump") 2>>"$LOG"; then
  say "DB 백업 완료"
  ls -1t "$BACKUP_DIR"/pre-deploy-*.dump 2>/dev/null | tail -n +11 | xargs -r rm -f   # 직전 10개만 보관
else
  rm -f "$dump"; die "DB 백업 실패(배포 중단)"
fi

# 4. 이미지 받기
say "이미지 받는 중"
docker compose pull -q >>"$LOG" 2>&1 || { cp -p "$HOME/.memorin-env.bak" .env; die "이미지 pull 실패(.env 원복함)"; }

# 5. backend 교체. 쉬는 자리에 새 버전을 먼저 띄우고, 준비된 뒤에 요청을 넘긴다.
mkdir -p "$ACTIVE_DIR"
active=$(sed -nE 's/.*(backend-(blue|green)):.*/\1/p' "$ACTIVE_CONF" 2>/dev/null || true)
if [ "$active" = backend-blue ]; then next=backend-green; else next=backend-blue; fi

unchanged=false
if [ -n "$active" ] && running "$active"; then
  want=$(docker compose config --hash "$active" | awk '{print $2}')
  have=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.config-hash"}}' "$(docker compose ps -q "$active")")
  [ "$want" != "$have" ] || unchanged=true
fi

if $unchanged; then
  say "backend 변경 없음($active 유지)"
  next=$active
else
  say "새 backend 띄우는 중($next)"
  if ! docker compose up -d "$next" >>"$LOG" 2>&1 || ! wait_backend "$next"; then
    docker compose logs --tail 200 "$next" >>"$LOG" 2>&1 || true
    docker compose rm -sf "$next" >>"$LOG" 2>&1 || true
    cp -p "$HOME/.memorin-env.bak" .env
    die "새 backend가 준비되지 않음. 이전 버전이 계속 서비스 중(.env 원복함)"
  fi
  if ! point_gateway_to "$next"; then
    docker compose rm -sf "$next" >>"$LOG" 2>&1 || true
    cp -p "$HOME/.memorin-env.bak" .env
    die "gateway 전환 실패. 이전 버전이 계속 서비스 중(.env 원복함)"
  fi
  say "요청을 $next(으)로 전환함"
fi

# 6. frontend와 gateway 갱신. 바뀐 것만 다시 만들어진다. gateway는 버전이나 설정이 바뀔 때만 해당한다.
#    frontend를 먼저 하는 이유: 예전 구성의 frontend가 바깥 포트를 쥐고 있으면 gateway가 뜨지 못한다.
docker compose up -d --no-deps frontend >>"$LOG" 2>&1 || die "frontend 갱신 실패"
docker compose up -d --no-deps gateway >>"$LOG" 2>&1 || die "gateway 갱신 실패"

# 7. 이전 backend 내리기. SIGTERM을 보내고 처리하던 요청이 끝나기를 기다린다(compose.yaml의 stop_grace_period).
if [ -n "$active" ] && [ "$active" != "$next" ]; then
  docker compose stop "$active" >>"$LOG" 2>&1 && docker compose rm -f "$active" >>"$LOG" 2>&1 || die "이전 backend 종료 실패($active)"
  say "이전 backend 내림($active)"
fi
#    자리를 나누기 전 구성의 backend 컨테이너가 남아 있으면 정리한다(처음 전환할 때 한 번).
project=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$(docker compose ps -q postgres)")
legacy=$(docker ps -aq --filter "label=com.docker.compose.project=$project" --filter "label=com.docker.compose.service=backend")
if [ -n "$legacy" ]; then
  docker stop -t 40 "$legacy" >>"$LOG" 2>&1 && docker rm "$legacy" >>"$LOG" 2>&1 || die "예전 구성의 backend 정리 실패"
  say "예전 구성의 backend 정리함"
fi

# 8. 헬스체크
say "헬스체크 대기(최대 ${HEALTH_TIMEOUT}초)"
port=$(grep -E '^FRONTEND_PORT=' .env | cut -d= -f2- || true)
[ -n "$port" ] || die ".env에 FRONTEND_PORT 없음"
deadline=$((SECONDS + HEALTH_TIMEOUT))
while :; do
  bad=""
  for c in postgres minio "$next" frontend gateway; do
    st=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$(docker compose ps -q "$c")" 2>/dev/null || echo missing)
    [ "$st" = "healthy" ] || bad="$bad $c:$st"
  done
  if [ -z "$bad" ] && curl -fsS -m 5 "http://127.0.0.1:${port}/api/health" >>"$LOG" 2>&1; then
    echo >>"$LOG"; say "배포 성공"
    exit 0
  fi
  [ "$SECONDS" -ge "$deadline" ] && die "헬스체크 시간 초과:$bad (서버의 ~/memorin-deploy.log와 docker compose logs 확인)"
  sleep 10
done
