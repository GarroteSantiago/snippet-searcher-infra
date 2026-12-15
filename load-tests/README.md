# Pruebas de carga y de estrés (Locust)

Para usar en vivo y ver cómo New Relic recibe el tráfico, las latencias, los errores y los trabajos en Redis.
Locust viene de nixpkgs, sin instalar nada:

```sh
nix shell nixpkgs#python3Packages.locust --command locust ...
```

## Usuarios (`locustfile.py`)

| Usuario | Token | Qué hace | Para qué sirve |
|---|---|---|---|
| `HealthUser` | no | `/api/health` y `/api/dependencies` | Carga liviana; ver los checks y que New Relic reciba tráfico |
| `ApiUser` | sí | Lista, abre un snippet, ve sus tests, reglas y lenguajes (solo lectura, con un snippet propio) | Un usuario normal |
| `StressUser` | sí | Crea y edita snippets sin pausa y vuelve a guardar las reglas de lint | Empuja Redis: cada acción publica trabajos que procesa el Runner, y guardar las reglas reprocesa todos sus snippets de golpe |

Los snippets de la prueba se borran al terminar. Sin `TOKEN` solo corre `HealthUser`.

## Token

Un JWT válido de la API, en `TOKEN`.

- Con el login local (compose): `TOKEN=$(dev/token.sh alice)`.
- Contra Auth0 (dev o prod): un access token de la API de un usuario de prueba. Lo mejor es el de un usuario
  descartable, porque `StressUser` crea y borra snippets a su nombre.

Dura una hora: para una prueba larga, sacar uno nuevo.

## Carga normal (con la interfaz web)

```sh
TOKEN=$(dev/token.sh alice) nix shell nixpkgs#python3Packages.locust --command \
  locust -f load-tests/locustfile.py -H http://localhost:8088
# http://localhost:8089: elegir usuarios y ritmo
```

Para correrlo sin interfaz: `--headless -u 20 -r 2 -t 5m` (20 usuarios, 2 por segundo, 5 minutos).
Para elegir tipos de usuario, sus nombres al final: `... HealthUser ApiUser`.

## Estrés escalonado (`shapes.py`)

Sube de a escalones hasta el máximo y termina sola (con la forma cargada no se usan `-u`, `-r` ni `-t`):

```sh
TOKEN=... nix shell nixpkgs#python3Packages.locust --command \
  locust -f load-tests/locustfile.py,load-tests/shapes.py --headless -H https://<dominio> StressUser ApiUser
```

| Variable | Default | |
|---|---|---|
| `STEP_USERS` | 5 | Usuarios que suma cada escalón |
| `STEP_SECONDS` | 60 | Duración de cada escalón |
| `MAX_USERS` | 40 | Tope; al pasarlo termina |

## Qué mirar en New Relic

- **Latencia p95 y errores** del servicio: `FROM Transaction SELECT percentile(duration, 95), percentage(count(*), WHERE error IS true) WHERE appName = 'snippet-service' TIMESERIES`.
- **Logs de NGINX**: los 502, 504 y 413 que no llegan a ningún servicio (`FROM Log WHERE service = 'nginx' FACET status`).
- **CPU y memoria de la VM** (el agente de infraestructura): `FROM SystemSample SELECT average(cpuPercent), average(memoryUsedPercent) TIMESERIES`.
- **Trabajos en Redis**: los gauges del stream (largo, atraso y pendientes) que `snippet-service` exporta por OTLP.
- **Alertas** (`observability/`): latencia p95 alta, tasa de errores, VM con CPU o memoria altas.

## Límites

- Contra la VM de dev (2 vCPU, 4 GB) se rompe pronto, y eso es lo que muestra la prueba. Tener cuidado de no
  correrla contra prod.
- `StressUser` vuelve a guardar las mismas reglas que leyó: no las cambia, pero reprocesa todos los snippets del usuario.
- Un error `503` de `/api/dependencies` cuenta como fallo a propósito: es una dependencia caída.
