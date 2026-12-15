#!/usr/bin/env bash
# Tests de la API (colección de Bruno en api-tests/) contra el sistema que se elija. Corre la
# colección entera: cada carpeta usa los tokens y el snippet de las anteriores.
#
#   dev/api-tests.sh                                  # local: el sistema de compose con el login local
#   dev/api-tests.sh dev                              # la VM de dev, con Auth0
#   dev/api-tests.sh prod                             # la VM de prod (pide CONFIRM_PROD=yes)
#   dev/api-tests.sh local --reporter-junit r.xml     # lo que sigue lo recibe bru
#
# local: lee HTTP_PORT del entorno o de .env; los usuarios son nuevos en cada corrida.
#
# dev y prod: entran por Auth0 con dos usuarios de prueba *dedicados* (el dueño y el lector, que
# la colección usa para probar compartir). Hacen falta en el entorno:
#   API_OWNER_USER, API_OWNER_PASSWORD, API_READER_USER, API_READER_PASSWORD
# La colección crea y borra snippets a nombre de esos usuarios y espera que no tengan otros ni
# reglas cambiadas. La aplicación de Auth0 tiene que permitir el grant "Password" (ver el README).
set -euo pipefail

cd "$(dirname "$0")/.."
target=local
case "${1:-}" in local | dev | prod) target=$1; shift ;; esac

args=()
case "$target" in
  local)
    if [ -z "${HTTP_PORT:-}" ] && [ -f .env ]; then
      HTTP_PORT="$(sed -n 's/^HTTP_PORT=//p' .env)"
    fi
    port="${HTTP_PORT:?falta HTTP_PORT}"
    args+=(--env-var "baseUrl=http://localhost:$port/api" --env-var "authUrl=http://auth.localhost:$port/snippet-searcher")
    ;;
  dev | prod)
    if [ "$target" = prod ] && [ "${CONFIRM_PROD:-}" != yes ]; then
      echo "prod: crea y borra snippets en producción. CONFIRM_PROD=yes para correrlo" >&2
      exit 1
    fi
    for v in API_OWNER_USER API_OWNER_PASSWORD API_READER_USER API_READER_PASSWORD; do
      [ -n "${!v:-}" ] || { echo "falta $v (ver el comentario de este script)" >&2; exit 1; }
    done
    args+=(--env-var "ownerUser=$API_OWNER_USER" --env-var "ownerPassword=$API_OWNER_PASSWORD"
      --env-var "readerUser=$API_READER_USER" --env-var "readerPassword=$API_READER_PASSWORD")
    ;;
esac

cd api-tests
exec bru run --env "$target" "${args[@]}" "$@"
