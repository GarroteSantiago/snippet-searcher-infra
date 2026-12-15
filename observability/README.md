# Observabilidad (New Relic)

Qué manda datos a New Relic y qué hay que crear en la cuenta. Lo que corre en las VMs sale del repo; lo que
vive en la cuenta (alertas, monitores, SLO, dashboard) lo crea `newrelic.sh`.

## Lo que corre en las VMs (`docker-stack.yml`)

| Qué | Cómo | Qué llega a New Relic |
|---|---|---|
| Agente Java de New Relic | En las imágenes de `snippet-service`, `printscript-runner` y `permission-service` (se carga con `NEW_RELIC_ENABLED=true` y la license key) | Trazas, `Transaction`, y los logs de la aplicación con su contexto (`Log`) |
| Micrometer por OTLP | `management.otlp.metrics` de cada servicio | Métricas, entre ellas los gauges del stream de Redis (largo, atraso, pendientes) |
| `nginx-logs` (Fluent Bit) | Lee el access log en JSON de NGINX (`/var/log/nginx/json.log`, un volumen compartido) y lo manda a la Log API (`observability/fluent-bit.conf`) | `Log` con `service = 'nginx'`: los 413, 502 y 504 que no llegan a ningún servicio, con el `request_id` |
| `newrelic-infra` | El agente de infraestructura, con el host en `/host` y el socket de Docker | `SystemSample`, `StorageSample`, `ContainerSample` de la VM (`displayName = snippet-searcher-<ambiente>`) |

El `request_id` de NGINX es el `X-Correlation-Id` que viaja por los servicios y por los mensajes de Redis: un
request se sigue de punta a punta buscándolo en `Log`.

Variables opcionales del environment de GitHub: `NEW_RELIC_LOG_HOST` (`log-api.eu.newrelic.com` si la cuenta
es de la región EU) y `OBSERVABILITY_REPLICAS` (`0` apaga `nginx-logs` y `newrelic-infra`).

**Memoria.** Las VMs tienen 4 GB y las JVM ya suman casi 3 GB con sus límites. `nginx-logs` (64 MB) y
`newrelic-infra` (192 MB) los suman. Si la VM se queda sin memoria, `OBSERVABILITY_REPLICAS=0`.

**Sin verificar.** No se desplegaron todavía: la imagen `fluent/fluent-bit:latest-debug` (trae `sh`, la normal
no) y la forma de arrancar `newrelic/infrastructure` (el comando `newrelic-infra-service`) hay que confirmarlos
en el primer despliegue. En Swarm el agente de infraestructura no puede usar `pid: host` ni `privileged`, así
que ve menos que en una instalación normal: CPU, memoria, disco y contenedores, sí.

## Lo que se crea en la cuenta (`newrelic.sh`)

```sh
NEW_RELIC_API_KEY=NRAK-... NEW_RELIC_ACCOUNT_ID=1234567 ALERT_EMAIL=yo@mail.com \
DOMAIN=<dominio del ambiente> observability/newrelic.sh dry-run dev    # muestra los pedidos sin mandarlos
...                                                       apply dev      # los manda; se puede repetir
```

Necesita una **user key** (`NRAK-...`, en *API keys*; la license key no sirve) y el id de la cuenta. Con
`NEW_RELIC_REGION=eu` usa la API de la región EU. Crea, por ambiente, lo que falte (no duplica):

| Qué | Detalle |
|---|---|
| Política de alertas | `Snippet Searcher - <ambiente>`, una alerta por condición |
| Condiciones | Error rate alto, latencia p95 alta, servicio sin tráfico ni datos, VM con CPU, memoria o disco altos, VM sin datos, sitio caído y backend caído (desde los monitores) |
| Aviso por mail | Destino, canal y workflow de `ALERT_EMAIL` para esa política |
| Monitores Synthetics | `https://<dominio>/` y `https://<dominio>/api/health`, cada 15 minutos (`SYNTH_PERIOD`; cada chequeo cuenta para la cuota de Synthetics de la cuenta) |
| SLO | `snippet-service - requests sin error`, 99 % en 28 días (ver `slo.md` del repo snippet-searcher-docs) |
| Dashboard | Requests, latencia p95, errores, NGINX por estado, CPU y memoria de la VM, logs |

**Probado contra una cuenta real (ambiente `dev`).** Se creó todo, una segunda corrida no creó nada (cada objeto se busca por nombre), y se ejecutó el NRQL de las 12 condiciones contra los datos: todas devuelven valores. Lo que se verificó que llega: `Transaction` de los tres servicios con `tags.environment`, `Log` de los servicios (se identifican con `entity.name`) y de NGINX (`service = 'nginx'`), `SystemSample` de la VM (`displayName = snippet-searcher-<ambiente>`), la métrica `snippets.listed` y trazas entre servicios (`parent.app`). Dos correcciones que salieron de probarlo: el workflow de avisos necesita `destinationsEnabled: true`, y el aviso va al mail del usuario de New Relic.

Para probar que las alertas disparan en vivo, ver `../load-tests/README.md`.
