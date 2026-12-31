#!/bin/bash
set -eo pipefail

pgroot=$(pwd)/pgdata
port=9999
socket_dir="/tmp/pgmoon-test-socket"

postgres_version=${DOCKER_POSTGRES_VERSION:-latest}
startup_timeout=15
removal_timeout=15

function fail_with_logs {
  echo "$(tput setaf 1)ERROR: $1$(tput sgr0)" >&2
  echo "$(tput setaf 3)Docker container logs:$(tput sgr0)" >&2
  docker logs pgmoon-test 2>&1 | tail -100 >&2
  exit 1
}

function makecerts {
  # https://www.postgresql.org/docs/9.5/static/ssl-tcp.html
  (
    cd $pgroot

    openssl req -new -passout pass:itchzone -text -out server.req -subj "/C=US/ST=Leafo/L=Leafo/O=Leafo/CN=itch.zone"
    openssl rsa -passin pass:itchzone -in privkey.pem -out server.key
    rm privkey.pem
    openssl req -x509 -sha1 -in server.req -text -key server.key -out server.crt
    chmod og-rwx server.key
  )
}

# docker stop can return before a --rm container has been removed, and its name
# can't be reused until then
function stop_container {
  docker stop pgmoon-test > /dev/null 2>&1 || true

  local start_time=$(date +%s)
  while docker container inspect pgmoon-test > /dev/null 2>&1; do
    if [ $(($(date +%s) - start_time)) -ge $removal_timeout ]; then
      fail_with_logs "Timed out waiting for the pgmoon-test container to be removed"
    fi
    sleep 0.1
  done
}

function start {
  # Stop any existing container first
  stop_container

  INIT_SCRIPT=""
  VOLUME_MOUNT=""
  PORT_MAPPING="-p 127.0.0.1:$port:5432/tcp"

  if [ "$1" = "ssl" ]; then
    INIT_SCRIPT="-v $(pwd)/spec/docker_enable_ssl.sh:/docker-entrypoint-initdb.d/docker_enable_ssl.sh"
  fi

  if [ "$1" = "unix" ]; then
    # Create socket directory if it doesn't exist
    if [ ! -d "$socket_dir" ]; then
      mkdir -p "$socket_dir"
      chmod 777 "$socket_dir"
    fi
    VOLUME_MOUNT="-v $socket_dir:/var/run/postgresql"
    # No TCP port mapping needed for unix socket mode
    PORT_MAPPING=""
  fi

  echo "$(tput setaf 4)Starting postgresql $postgres_version (docker run) $1 $(tput sgr0)"
  docker run --rm --name pgmoon-test \
    $PORT_MAPPING \
    -e POSTGRES_PASSWORD=pgmoon \
    $INIT_SCRIPT \
    $VOLUME_MOUNT \
    -d \
    postgres:$postgres_version > /dev/null


  # -v "$pgroot:/var/lib/postgresql/data" \ # this can be used to inspect logs since we'll have the server data dir available after the sever stops

  echo "$(tput setaf 4)Waiting for server to be ready (timeout: ${startup_timeout}s)$(tput sgr0)"
  start_time=$(date +%s)

  if [ "$1" = "unix" ]; then
    # For unix socket mode, we need to wait past the init restart cycle.
    # During init, postgres listens on unix socket with listen_addresses='',
    # then shuts down and restarts in production mode.
    # Require 3 successful connections with delays to ensure we're past init.
    success_count=0
    while [ $success_count -lt 3 ]; do
      if [ $(($(date +%s) - start_time)) -ge $startup_timeout ]; then
        fail_with_logs "Timed out waiting for PostgreSQL to be ready (unix socket mode)"
      fi
      if PGHOST="$socket_dir" PGUSER=postgres PGPASSWORD=pgmoon psql -c 'SELECT 1' > /dev/null 2>&1; then
        success_count=$((success_count + 1))
      else
        success_count=0
      fi
      sleep 0.3
    done
  else
    while ! PGHOST=127.0.0.1 PGPORT=$port PGUSER=postgres PGPASSWORD=pgmoon psql -c 'SELECT pg_reload_conf()' > /dev/null 2>&1; do
      if [ $(($(date +%s) - start_time)) -ge $startup_timeout ]; then
        fail_with_logs "Timed out waiting for PostgreSQL to be ready (TCP mode)"
      fi
      sleep 0.1
    done
  fi
  echo "$(tput setaf 4)Server is ready$(tput sgr0)"
}

function stop {
  stop_container
}

function start_legacy {
  [ -d "${pgroot}" ] && rm -rf $pgroot
  initdb --locale 'en_US.UTF-8' -E 'UTF8' -A 'trust' -D $pgroot

  if [ "$1" = "ssl" ]; then
    # install ssl
    makecerts

    echo "
ssl = on
ssl_cert_file = '${pgroot}/server.crt'
ssl_key_file = '${pgroot}/server.key'
# ssl_ca_file = ''
# ssl_crl_file = ''
    " >> $pgroot/postgresql.conf
  fi

  postgresql-check-db-dir $pgroot
  PGPORT=$port pg_ctl -s -o '-k /tmp' -D $pgroot start -w
  createuser -h localhost -p $port -w -s postgres
  createdb -h localhost -p $port -U postgres pgmoon_test
}

function stop_legacy {
  pg_ctl -s -D $pgroot stop -m fast
}

case "$1" in
  start)
    start "$2"
    ;;
  stop)
    stop
    ;;
  *)
    echo "usage: spec/postgres.sh {start|stop}"
esac
