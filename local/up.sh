#!/usr/bin/env bash
# Sobe a API em um cluster kind local. Pode ser executado novamente após mudar o código.
#   ./local/up.sh            sobe ou atualiza
#   ./local/up.sh down       apaga o cluster e os dados
set -euo pipefail
cd "$(dirname "$0")"

CLUSTER=mecanica
API_DIR="${API_DIR:-../../api.mecanica}"
k() { kubectl --context "kind-$CLUSTER" "$@"; }

if [ "${1:-}" = down ]; then
    exec kind delete cluster --name "$CLUSTER"
fi

if ! kind get clusters | grep -qx "$CLUSTER"; then
    previous=$(kubectl config current-context 2>/dev/null || true)
    kind create cluster --config kind.yaml
    # O kind troca o contexto atual; devolve o que estava em uso.
    [ -z "$previous" ] || kubectl config use-context "$previous" >/dev/null
fi

docker build -t api-oficina:local "$API_DIR"
kind load docker-image api-oficina:local --name "$CLUSTER"

k apply -f ../k8s/namespace.yaml
if ! k -n mecanica get secret api-secrets >/dev/null 2>&1; then
    k -n mecanica create secret generic api-secrets \
        --from-literal=POSTGRES_USER=oficina \
        --from-literal=POSTGRES_PASSWORD="$(openssl rand -hex 16)" \
        --from-literal=JWT_SECRET="$(openssl rand -hex 32)" \
        --from-literal=INITIAL_MANAGER_PASSWORD=Temporaria123
fi

k -n mecanica delete job api-migrate --ignore-not-found
kubectl kustomize --load-restrictor LoadRestrictionsNone . | k apply -f -
k -n mecanica rollout status deployment/postgres --timeout=5m
k -n mecanica wait --for=condition=complete job/api-migrate --timeout=5m
# A tag da imagem não muda, então os pods precisam ser recriados.
k -n mecanica rollout restart deployment/api
k -n mecanica rollout status deployment/api --timeout=5m

cat <<MSG

Pronto. Em outro terminal:
  kubectl --context kind-$CLUSTER -n mecanica port-forward svc/api 8080:80
  http://localhost:8080/docs
Primeiro acesso: admin@admin.com, senha temporária Temporaria123
E-mails (MailHog):
  kubectl --context kind-$CLUSTER -n mecanica port-forward svc/mailhog 8025:8025
MSG
