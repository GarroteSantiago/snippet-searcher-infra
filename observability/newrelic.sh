#!/usr/bin/env bash
# Crea en New Relic lo que no vive en el repo: la política de alertas con sus condiciones, el mail que
# avisa, los monitores Synthetics, el SLO y el dashboard. Por la API NerdGraph, con curl y jq.
#
#   NEW_RELIC_API_KEY=NRAK-... NEW_RELIC_ACCOUNT_ID=1234567 ALERT_EMAIL=yo@mail.com \
#   DOMAIN=snippets-dev.northcentralus.cloudapp.azure.com observability/newrelic.sh apply dev
#
#   observability/newrelic.sh apply <dev|prod>      crea lo que falta (se puede repetir: no duplica)
#   observability/newrelic.sh dry-run <dev|prod>    muestra los pedidos a NerdGraph sin mandarlos
#
# NEW_RELIC_API_KEY es una *user key* (NRAK-...: la de licencia no sirve) y NEW_RELIC_REGION es `us`
# (por defecto) o `eu`. DOMAIN es el dominio público del ambiente, para los monitores. No se probó contra
# una cuenta real: los errores de NerdGraph se muestran tal cual, para corregir la consulta.
set -euo pipefail

mode=${1:?uso: observability/newrelic.sh apply|dry-run <dev|prod>}
env=${2:?falta el ambiente (dev o prod)}
case "$env" in dev | prod) ;; *) echo "ambiente desconocido: $env" >&2; exit 1 ;; esac

account=${NEW_RELIC_ACCOUNT_ID:?falta NEW_RELIC_ACCOUNT_ID}
domain=${DOMAIN:?falta DOMAIN (el dominio público del ambiente)}
email=${ALERT_EMAIL:?falta ALERT_EMAIL (adónde llegan los avisos)}
[ "$mode" = dry-run ] || : "${NEW_RELIC_API_KEY:?falta NEW_RELIC_API_KEY (una user key NRAK-...)}"
endpoint=https://api.newrelic.com/graphql
[ "${NEW_RELIC_REGION:-us}" != eu ] || endpoint=https://api.eu.newrelic.com/graphql

# Lo que reportan los agentes: el nombre de cada servicio y la etiqueta del ambiente (NEW_RELIC_LABELS)
app=snippet-service
apps="'snippet-service', 'printscript-runner', 'permission-service'"
tag="tags.environment = '$env'"
policy="Snippet Searcher - $env"

# gql <consulta> <variables en json>: manda el pedido y devuelve .data, o termina con los errores
gql() {
    local body
    body=$(jq -n --arg q "$1" --argjson v "$2" '{query: $q, variables: $v}')
    if [ "$mode" = dry-run ]; then
        echo "--- $(echo "$1" | head -1 | cut -c1-90)" >&2
        echo "$2" | jq -c . >&2
        echo '{}'
        return
    fi
    local out
    out=$(curl -sS "$endpoint" -H "Content-Type: application/json" -H "API-Key: $NEW_RELIC_API_KEY" -d "$body")
    if [ "$(echo "$out" | jq '.errors // [] | length')" -gt 0 ]; then
        echo "NerdGraph respondió con errores:" >&2
        echo "$out" | jq '.errors' >&2
        exit 1
    fi
    echo "$out" | jq '.data'
}

# La política: una por ambiente, una alerta por condición
policy_id=$(gql 'query($a:Int!,$n:String!){actor{account(id:$a){alerts{policiesSearch(searchCriteria:{name:$n}){policies{id name}}}}}}' \
    "$(jq -n --argjson a "$account" --arg n "$policy" '{a:$a,n:$n}')" |
    jq -r --arg n "$policy" '.actor.account.alerts.policiesSearch.policies // [] | map(select(.name == $n)) | .[0].id // empty')
if [ -z "$policy_id" ]; then
    policy_id=$(gql 'mutation($a:Int!,$n:String!){alertsPolicyCreate(accountId:$a,policy:{name:$n,incidentPreference:PER_CONDITION}){id}}' \
        "$(jq -n --argjson a "$account" --arg n "$policy" '{a:$a,n:$n}')" | jq -r '.alertsPolicyCreate.id // "DRY-RUN"')
    echo "política '$policy' creada ($policy_id)"
else
    echo "política '$policy' ya existe ($policy_id)"
fi

existing=$(gql 'query($a:Int!,$p:ID!){actor{account(id:$a){alerts{nrqlConditionsSearch(searchCriteria:{policyId:$p}){nrqlConditions{name}}}}}}' \
    "$(jq -n --argjson a "$account" --arg p "$policy_id" '{a:$a,p:$p}')" |
    jq -r '.actor.account.alerts.nrqlConditionsSearch.nrqlConditions // [] | .[].name')

# condition <nombre> <nrql> <umbral> <operador ABOVE|BELOW> <segundos> <pérdida de señal en segundos o 0>
condition() {
    local name=$1 nrql=$2 threshold=$3 operator=$4 duration=$5 loss=$6
    if echo "$existing" | grep -qxF "$name"; then echo "condición '$name' ya existe"; return; fi
    local cond
    # Con variables, los enums de GraphQL van como strings
    cond=$(jq -n --arg name "$name" --arg nrql "$nrql" --argjson t "$threshold" --arg op "$operator" \
        --argjson d "$duration" --argjson loss "$loss" '
        {name: $name, enabled: true, nrql: {query: $nrql}, valueFunction: "SINGLE_VALUE",
         signal: {aggregationWindow: 60, aggregationMethod: "EVENT_FLOW", aggregationDelay: 120},
         terms: [{threshold: $t, thresholdDuration: $d, thresholdOccurrences: "ALL", operator: $op, priority: "CRITICAL"}],
         violationTimeLimitSeconds: 86400}
        | if $loss > 0 then . + {expiration: {expirationDuration: $loss, openViolationOnExpiration: true, closeViolationsOnExpiration: false}} else . end')
    gql 'mutation($a:Int!,$p:ID!,$c:AlertsNrqlConditionStaticInput!){alertsNrqlConditionStaticCreate(accountId:$a,policyId:$p,condition:$c){id name}}' \
        "$(jq -n --argjson a "$account" --arg p "$policy_id" --argjson c "$cond" '{a:$a,p:$p,c:$c}')" >/dev/null
    echo "condición '$name' creada"
}

# Los servicios y la aplicación
condition "Error rate alto ($env)" \
    "SELECT percentage(count(*), WHERE error IS true) FROM Transaction WHERE appName IN ($apps) AND $tag" 5 ABOVE 300 0
condition "Latencia p95 alta ($env)" \
    "SELECT percentile(duration, 95) FROM Transaction WHERE appName = '$app' AND $tag" 2 ABOVE 300 0
condition "Servicio sin tráfico ni datos ($env)" \
    "SELECT count(*) FROM Transaction WHERE appName = '$app' AND $tag" 1 BELOW 600 600
# El SLO (99 % sin error, presupuesto de 1 %) gastándose más rápido de lo normal: quemar el presupuesto del mes
# en 2 días (14,4 veces el ritmo normal, mirando 1 h) o en 5 días (6 veces, mirando 6 h)
condition "SLO: presupuesto de error, quema rápida ($env)" \
    "SELECT percentage(count(*), WHERE error IS true) FROM Transaction WHERE appName = '$app' AND $tag" 14.4 ABOVE 3600 0
condition "SLO: presupuesto de error, quema lenta ($env)" \
    "SELECT percentage(count(*), WHERE error IS true) FROM Transaction WHERE appName = '$app' AND $tag" 6 ABOVE 21600 0
# Lo que ningún error técnico muestra: la lista vacía sin filtros es "mis snippets desaparecieron"
condition "Listas vacías en aumento ($env)" \
    "SELECT filter(sum(snippets.listed), WHERE empty = 'true' AND filtered = 'false') * 100 / filter(sum(snippets.listed), WHERE filtered = 'false') FROM Metric WHERE service = '$app' AND environment = '$env'" 50 ABOVE 900 0
# La VM (necesita el servicio newrelic-infra del stack)
condition "VM - CPU alta ($env)" \
    "SELECT average(cpuPercent) FROM SystemSample WHERE displayName = 'snippet-searcher-$env'" 90 ABOVE 300 0
condition "VM - Memoria alta ($env)" \
    "SELECT average(memoryUsedPercent) FROM SystemSample WHERE displayName = 'snippet-searcher-$env'" 90 ABOVE 300 0
condition "VM - Disco lleno ($env)" \
    "SELECT max(diskUsedPercent) FROM StorageSample WHERE displayName = 'snippet-searcher-$env'" 90 ABOVE 300 0
condition "VM - Sin datos ($env)" \
    "SELECT count(*) FROM SystemSample WHERE displayName = 'snippet-searcher-$env'" 1 BELOW 300 600
# Lo que ve un visitante de afuera (los monitores de más abajo)
condition "Sitio caído ($env)" \
    "SELECT count(*) FROM SyntheticCheck WHERE monitorName = 'Snippet Searcher $env - sitio' AND result = 'FAILED'" 0 ABOVE 300 0
condition "Backend caído ($env)" \
    "SELECT count(*) FROM SyntheticCheck WHERE monitorName = 'Snippet Searcher $env - /api/health' AND result = 'FAILED'" 0 ABOVE 300 0

# El aviso por mail: destino, canal y workflow que mira esta política. Cada uno se busca por nombre y se
# crea si falta, así se puede volver a correr aunque una corrida anterior se haya cortado a la mitad
nname="snippet-searcher-$env"
dest_id=$(gql 'query($a:Int!){actor{account(id:$a){aiNotifications{destinations(filters:{type:EMAIL}){entities{id name}}}}}}' \
    "$(jq -n --argjson a "$account" '{a:$a}')" | jq -r --arg n "$nname" '.actor.account.aiNotifications.destinations.entities // [] | map(select(.name == $n)) | .[0].id // empty')
if [ -z "$dest_id" ]; then
    dest_id=$(gql 'mutation($a:Int!,$d:AiNotificationsDestinationInput!){aiNotificationsCreateDestination(accountId:$a,destination:$d){destination{id}}}' \
        "$(jq -n --argjson a "$account" --arg n "$nname" --arg e "$email" \
            '{a:$a,d:{type:"EMAIL",name:$n,properties:[{key:"email",value:$e}]}}')" | jq -r '.aiNotificationsCreateDestination.destination.id // "DRY-RUN"')
    echo "destino de mail creado ($dest_id)"
else
    echo "destino de mail ya existe ($dest_id)"
fi
channel_id=$(gql 'query($a:Int!){actor{account(id:$a){aiNotifications{channels(filters:{type:EMAIL}){entities{id name}}}}}}' \
    "$(jq -n --argjson a "$account" '{a:$a}')" | jq -r --arg n "$nname" '.actor.account.aiNotifications.channels.entities // [] | map(select(.name == $n)) | .[0].id // empty')
if [ -z "$channel_id" ]; then
    channel_id=$(gql 'mutation($a:Int!,$c:AiNotificationsChannelInput!){aiNotificationsCreateChannel(accountId:$a,channel:$c){channel{id}}}' \
        "$(jq -n --argjson a "$account" --arg n "$nname" --arg d "$dest_id" \
            '{a:$a,c:{type:"EMAIL",name:$n,destinationId:$d,product:"IINT",properties:[{key:"subject",value:"{{ issueTitle }}"}]}}')" | jq -r '.aiNotificationsCreateChannel.channel.id // "DRY-RUN"')
    echo "canal de mail creado ($channel_id)"
else
    echo "canal de mail ya existe ($channel_id)"
fi
workflow_id=$(gql 'query($a:Int!){actor{account(id:$a){aiWorkflows{workflows{entities{id name}}}}}}' \
    "$(jq -n --argjson a "$account" '{a:$a}')" | jq -r --arg n "$nname" '.actor.account.aiWorkflows.workflows.entities // [] | map(select(.name == $n)) | .[0].id // empty')
if [ -z "$workflow_id" ]; then
    gql 'mutation($a:Int!,$w:AiWorkflowsCreateWorkflowInput!){aiWorkflowsCreateWorkflow(accountId:$a,createWorkflowData:$w){workflow{id}}}' \
        "$(jq -n --argjson a "$account" --arg n "$nname" --arg c "$channel_id" --arg p "$policy_id" \
            '{a:$a,w:{name:$n,workflowEnabled:true,destinationsEnabled:true,mutingRulesHandling:"NOTIFY_ALL_ISSUES",destinationConfigurations:[{channelId:$c,notificationTriggers:["ACTIVATED"]}],issuesFilter:{name:"policy",type:"FILTER",predicates:[{attribute:"labels.policyIds",operator:"EXACTLY_MATCHES",values:[$p]}]}}}')" >/dev/null
    echo "workflow de aviso creado: las alertas de '$policy' llegan a $email"
else
    echo "workflow de aviso ya existe ($workflow_id)"
fi

# monitor <nombre> <url>: un chequeo desde afuera (SYNTH_PERIOD, por defecto cada 15 minutos: cada chequeo
# cuenta para la cuota de Synthetics de la cuenta)
period=${SYNTH_PERIOD:-EVERY_15_MINUTES}
monitor() {
    local name=$1 url=$2 found
    found=$(gql 'query($q:String!){actor{entitySearch(query:$q){results{entities{guid}}}}}' \
        "$(jq -n --arg q "domain = 'SYNTH' AND type = 'MONITOR' AND name = '$name'" '{q:$q}')" | jq -r '.actor.entitySearch.results.entities // [] | .[0].guid // empty')
    if [ -n "$found" ]; then echo "monitor '$name' ya existe"; return; fi
    gql 'mutation($a:Int!,$m:SyntheticsCreateSimpleMonitorInput!){syntheticsCreateSimpleMonitor(accountId:$a,monitor:$m){errors{description}}}' \
        "$(jq -n --argjson a "$account" --arg n "$name" --arg u "$url" --arg p "$period" \
            '{a:$a,m:{name:$n,uri:$u,period:$p,status:"ENABLED",locations:{public:["AWS_US_EAST_1"]}}}')" >/dev/null
    echo "monitor '$name' creado"
}
monitor "Snippet Searcher $env - sitio" "https://$domain/"
monitor "Snippet Searcher $env - /api/health" "https://$domain/api/health"

# El SLO: requests sin error de snippet-service, 99 % en 28 días (snippet-searcher-docs/slo.md)
guid=$(gql 'query($q:String!){actor{entitySearch(query:$q){results{entities{guid}}}}}' \
    "$(jq -n --arg q "domain = 'APM' AND type = 'APPLICATION' AND name = '$app'" '{q:$q}')" | jq -r '.actor.entitySearch.results.entities // [] | .[0].guid // empty')
slo_name="$app - requests sin error ($env)"
existing_slo=""
[ -z "$guid" ] || existing_slo=$(gql 'query($g:EntityGuid!){actor{entity(guid:$g){serviceLevel{indicators{id name}}}}}' "$(jq -n --arg g "$guid" '{g:$g}')" | jq -r --arg n "$slo_name" '.actor.entity.serviceLevel.indicators // [] | map(select(.name == $n)) | .[0].id // empty')
if [ -n "$existing_slo" ]; then
    echo "SLO '$slo_name' ya existe ($existing_slo)"
elif [ -z "$guid" ] && [ "$mode" != dry-run ]; then
    echo "SLO: no hay una aplicación '$app' en la cuenta todavía (la crea el agente al recibir tráfico): volver a correr" >&2
else
    gql 'mutation($g:EntityGuid!,$s:ServiceLevelIndicatorCreateInput!){serviceLevelCreate(entityGuid:$g,indicator:$s){id name}}' \
        "$(jq -n --arg g "${guid:-DRY-RUN}" --arg n "$slo_name" --argjson a "$account" \
            --arg valid "appName = '$app' AND $tag" --arg good "appName = '$app' AND $tag AND error IS false" \
            '{g:$g,s:{name:$n,description:"Porcentaje de requests sin error (snippet-searcher-docs/slo.md)",
                events:{accountId:$a,validEvents:{from:"Transaction",where:$valid},goodEvents:{from:"Transaction",where:$good}},
                objectives:[{target:99,timeWindow:{rolling:{count:28,unit:"DAY"}}}]}}')" >/dev/null
    echo "SLO '$slo_name' creado"
fi

# El dashboard
dash="Snippet Searcher - $env"
widget() {
    jq -n --arg t "$1" --arg q "$2" --arg v "$3" --argjson a "$account" --argjson c "$4" --argjson r "$5" \
        '{title:$t,layout:{column:$c,row:$r,width:6,height:3},visualization:{id:$v},rawConfiguration:{nrqlQueries:[{accountIds:[$a],query:$q}]}}'
}
widgets=$(jq -s . <(
    widget "Requests por servicio" "SELECT count(*) FROM Transaction WHERE appName IN ($apps) AND $tag FACET appName TIMESERIES" viz.line 1 1
    widget "Latencia p95" "SELECT percentile(duration, 95) FROM Transaction WHERE appName IN ($apps) AND $tag FACET appName TIMESERIES" viz.line 7 1
    widget "Errores (%)" "SELECT percentage(count(*), WHERE error IS true) FROM Transaction WHERE appName IN ($apps) AND $tag TIMESERIES" viz.line 1 4
    widget "NGINX por estado" "SELECT count(*) FROM Log WHERE service = 'nginx' AND environment = '$env' FACET status TIMESERIES" viz.area 7 4
    widget "VM: CPU y memoria" "SELECT average(cpuPercent), average(memoryUsedPercent) FROM SystemSample WHERE displayName = 'snippet-searcher-$env' TIMESERIES" viz.line 1 7
    widget "Logs de los servicios" "SELECT count(*) FROM Log WHERE entity.name IN ($apps) FACET entity.name, level TIMESERIES" viz.area 7 7
    widget "Listados vacíos y no vacíos" "SELECT sum(snippets.listed) FROM Metric WHERE service = '$app' AND environment = '$env' FACET empty, filtered TIMESERIES" viz.area 1 13
    widget "Servicios que atraviesa cada request (trazas)" "SELECT uniques(appName) AS servicios, count(*) AS tramos, max(duration) AS 'duración máx (s)' FROM Span WHERE appName IN ($apps) FACET trace.id LIMIT 15" viz.table 1 10
    widget "Tiempo por servicio en un request" "SELECT average(duration) FROM Span WHERE appName IN ($apps) AND span.kind = 'server' FACET appName TIMESERIES" viz.line 7 10
))
found=$(gql 'query($q:String!){actor{entitySearch(query:$q){results{entities{guid}}}}}' \
    "$(jq -n --arg q "type = 'DASHBOARD' AND name = '$dash'" '{q:$q}')" | jq -r '.actor.entitySearch.results.entities // [] | .[0].guid // empty')
if [ -n "$found" ]; then
    echo "dashboard '$dash' ya existe"
else
    gql 'mutation($a:Int!,$d:DashboardInput!){dashboardCreate(accountId:$a,dashboard:$d){entityResult{guid}errors{description}}}' \
        "$(jq -n --argjson a "$account" --arg n "$dash" --argjson w "$widgets" '{a:$a,d:{name:$n,permissions:"PUBLIC_READ_WRITE",pages:[{name:$n,widgets:$w}]}}')" >/dev/null
    echo "dashboard '$dash' creado"
fi
