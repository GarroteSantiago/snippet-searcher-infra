#!/usr/bin/env bash
# Da acceso a Azure al workflow Deploy, para prender la VM antes de desplegar y apagarla después.
# Sin secretos: GitHub se autentica con OIDC (una credencial federada por environment) en una app
# de Entra que solo puede manejar las VMs del resource group. Se corre una vez, con az y gh logueados;
# volver a correrlo no duplica nada.
#
#   scripts/setup-azure-oidc.sh
set -euo pipefail

RESOURCE_GROUP=snippet-searcher
REPO=GarroteSantiago/snippet-searcher-infra
APP_NAME=snippet-searcher-deploy

subscription=$(az account show --query id -o tsv)
tenant=$(az account show --query tenantId -o tsv)
scope=$(az group show -n "$RESOURCE_GROUP" --query id -o tsv)

app=$(az ad app list --display-name "$APP_NAME" --query "[0].appId" -o tsv)
if [ -z "$app" ]; then
    app=$(az ad app create --display-name "$APP_NAME" --query appId -o tsv)
    echo "app $APP_NAME creada"
fi
az ad sp show --id "$app" >/dev/null 2>&1 || az ad sp create --id "$app" >/dev/null

# El job de Deploy corre en el environment dev o prod: ese es el subject del token de GitHub. En este repo
# GitHub lo arma con los ids del dueño y del repo (repo:<dueño>@<id>/<repo>@<id>:environment:<env>), no con
# los nombres solos: con los nombres Azure responde AADSTS700213 (no matching federated identity record)
owner_id=$(gh api "repos/$REPO" -q .owner.id)
repo_id=$(gh api "repos/$REPO" -q .id)
subject_prefix="repo:${REPO%/*}@$owner_id/${REPO#*/}@$repo_id"
for env in dev prod; do
    if ! az ad app federated-credential show --id "$app" --federated-credential-id "github-$env" >/dev/null 2>&1; then
        az ad app federated-credential create --id "$app" --parameters "{
            \"name\": \"github-$env\",
            \"issuer\": \"https://token.actions.githubusercontent.com\",
            \"subject\": \"$subject_prefix:environment:$env\",
            \"audiences\": [\"api://AzureADTokenExchange\"]
        }" >/dev/null
        echo "credencial federada para $env creada"
    fi
done

# El service principal recién creado tarda en verse para asignarle roles
until az role assignment list --assignee "$app" --scope "$scope" >/dev/null 2>&1; do sleep 5; done
if ! az role assignment list --assignee "$app" --scope "$scope" --query "[].roleDefinitionName" -o tsv | grep -qx "Virtual Machine Contributor"; then
    until az role assignment create --assignee "$app" --role "Virtual Machine Contributor" --scope "$scope" >/dev/null 2>&1; do sleep 5; done
    echo "rol Virtual Machine Contributor sobre $RESOURCE_GROUP asignado"
fi

# No son secretos: identifican la app, el tenant y la suscripción
gh variable set AZURE_CLIENT_ID -R "$REPO" -b "$app"
gh variable set AZURE_TENANT_ID -R "$REPO" -b "$tenant"
gh variable set AZURE_SUBSCRIPTION_ID -R "$REPO" -b "$subscription"
echo "listo: el workflow Deploy puede prender y apagar las VMs"
