# Manifestos Kubernetes: API Oficina Mecânica

A API roda no namespace `mecanica`. Em produção, o PostgreSQL e o SMTP são externos ao cluster; localmente, eles rodam dentro de um cluster kind.

## Arquitetura

![Desenho do sistema](system-design.png)

O diagrama mostra a arquitetura alvo da Fase 2, na AWS:

- **Requisição:** usuários → load balancer (HTTPS, sub-rede pública) → pods da API no Amazon EKS (sub-redes privadas) → RDS PostgreSQL.
- **Deploy:** o GitHub Actions publica a imagem no Amazon ECR e aplica os manifestos; os pods baixam a nova imagem.
- **Infraestrutura:** o Terraform cria os recursos da AWS, em uma VPC com 2 zonas de disponibilidade.

Este repositório não contém o código do Terraform nem o workflow do GitHub Actions. Os manifestos também diferem do diagrama: não há Ingress nem load balancer (o Service é `ClusterIP`), e o HPA escala com 50% de CPU ou memória, não com 70% de CPU.

Os caminhos e comandos abaixo são relativos à raiz do repositório.

## Arquivos

| Arquivo | Recurso | Finalidade |
| --- | --- | --- |
| `k8s/namespace.yaml` | Namespace `mecanica` | Agrupa todos os outros recursos |
| `k8s/configmap.yaml` | ConfigMap `api-config` | Configurações não sensíveis |
| `k8s/secret.example.yaml` | Secret `api-secrets` | Modelo para as credenciais |
| `k8s/migrate-job.yaml` | Job `api-migrate` | Cria e migra o esquema do banco |
| `k8s/deployment.yaml` | Deployment `api` | Executa a API |
| `k8s/service.yaml` | Service `api` | Porta 80 para a porta 3000 do contêiner, somente interno |
| `k8s/hpa.yaml` | HorizontalPodAutoscaler `api-hpa` | Escala o Deployment |
| `local/` | kind, Kustomize, PostgreSQL, MailHog | Ambiente local |

## Configuração

O Deployment e o Job carregam o ConfigMap e o Secret como variáveis de ambiente.

### ConfigMap

| Chave | Padrão | Observações |
| --- | --- | --- |
| `NODE_ENV`, `HOST`, `PORT` | `production`, `0.0.0.0`, `3000` | |
| `POSTGRES_HOST` | marcador | **Substitua** pelo endpoint do banco |
| `POSTGRES_PORT`, `POSTGRES_DB` | `5432`, `oficina` | |
| `SMTP_HOST` | marcador | **Substitua** pelo servidor SMTP |
| `SMTP_PORT` | `587` | |
| `SMTP_SECURE` | `false` | `true` somente para TLS direto (porta 465) |
| `SMTP_FROM` | `noreply@mecanica.com` | Endereço do remetente |
| `FRONTEND_URL` | `https://oficina.example.com` | **Substitua.** Base dos links de aprovação; HTTPS obrigatório fora de localhost |
| `APPROVAL_TOKEN_TTL_MINUTES` | `10080` | 7 dias; máximo de 525600 |
| `BI_REORDER_POINT` | `0` | Ponto de reposição usado nos indicadores de BI |

### Secret

| Chave | Observações |
| --- | --- |
| `POSTGRES_USER`, `POSTGRES_PASSWORD` | Credenciais do banco |
| `JWT_SECRET` | Mínimo de 32 bytes: `openssl rand -hex 32` |
| `INITIAL_MANAGER_PASSWORD` | Senha temporária de `admin@admin.com` |
| `SMTP_USER`, `SMTP_PASS` | Vazios se o SMTP não exigir autenticação |

Copie o modelo para `k8s/secret.yaml` (ignorado pelo Git) e preencha.

As variáveis de ambiente são lidas apenas na inicialização. Depois de alterar o ConfigMap ou o Secret, execute `kubectl -n mecanica rollout restart deployment/api`.

## Comportamento das cargas de trabalho

### Deployment

- **Rollout:** `maxSurge: 1`, `maxUnavailable: 0`, ou seja, os pods antigos permanecem até os novos ficarem prontos.
- **Recursos:** requests de 250m de CPU e 256Mi; limits de 500m de CPU e 1Gi.
- **Segurança:** sistema de arquivos raiz somente leitura, sem escalonamento de privilégios, todas as capabilities removidas.
- **Probes** (a cada 10s, timeout de 5s):

| Probe | Caminho | Efeito da falha |
| --- | --- | --- |
| startup | `/health` | Reinicia após 30 falhas (cerca de 5 minutos) |
| liveness | `/health` | Reinicia após 3 falhas |
| readiness | `/ready` | Remove o pod do Service após 3 falhas |

`/health` não acessa o banco; `/ready` executa `SELECT 1` e responde `503` se o PostgreSQL estiver indisponível. Assim, uma queda do banco tira os pods do Service, mas não os reinicia.

### Job de migração

Executa `node dist/infra/database/migrate.js` com a mesma imagem da API. Aplica o esquema base em um banco vazio e depois as migrações pendentes. Permite 3 novas tentativas dentro de 5 minutos.

### Autoscaling

- De 2 a 4 réplicas, com meta de 50% de uso médio de CPU ou memória **em relação aos requests**.
- Aumento: 1 pod a cada 15s, sem espera.
- Redução: após uma janela de estabilização de 5 minutos, 1 pod a cada 15s.
- Exige o `metrics-server` no cluster.

## Capacidade

Referência inicial de dimensionamento, obtida com o [teste de carga da API](https://github.com/15soat-fiap-45/api.mecanica/tree/main/loadtest). Foi medida em **uma máquina local com Docker Compose** (um processo da API, sem limites de CPU), não no Kubernetes nem na AWS. Repita o teste no cluster antes de tratar estes números como capacidade real.

Cada usuário envia uma requisição a cada 10s. Valores médios; 1000m equivalem a uma thread da máquina de teste.

| Usuários | Requisições/s | CPU da API | RAM da API | CPU do PostgreSQL | Resultado |
| --- | --- | --- | --- | --- | --- |
| 1.000 | 100 | 110m | 112 MiB | 460m | Aprovado |
| 10.000 | 1.000 | 580m | 191 MiB | 2630m | Aprovado |
| 100.000 | 10.000 | 790m | 759 MiB | 7520m | Reprovado: 8,9% de erros, p95 de 10s |

O que isso indica para os manifestos:

- **CPU:** a meta do HPA é de 125m por pod (50% de 250m). Os 580m de 10.000 usuários passam do limit de um pod (500m) e, divididos por 4, ainda ficam acima da meta: o HPA deve chegar ao máximo de 4 réplicas, sem folga para crescer.
- **Memória:** a meta é de 128Mi por pod. Com até 1.000 usuários em um único processo, o uso ficou abaixo dela; com 10.000, acima. O uso por pod com a carga dividida não foi medido.
- **Banco:** o PostgreSQL é o maior consumidor de CPU, e mais réplicas da API não resolvem isso. Dimensione o RDS primeiro.
- **Conexões:** cada pod abre até 10 conexões (padrão do `pg`), ou seja, até 40 com 4 réplicas e 50 durante um rollout. O `max_connections` do banco precisa comportar isso.

## Deploy em um cluster

Pré-requisitos: imagem publicada em um registro, PostgreSQL e servidor SMTP acessíveis, `k8s/secret.yaml` preenchido e marcadores do ConfigMap substituídos.

```bash
IMAGE="<AWS_ACCOUNT_ID>.dkr.ecr.<REGION>.amazonaws.com/api-oficina:<TAG>"
render() { sed "s|image: \".*\"|image: \"$IMAGE\"|" "$1"; }

kubectl apply -f k8s/namespace.yaml
kubectl apply -f k8s/configmap.yaml -f k8s/secret.yaml

kubectl -n mecanica delete job api-migrate --ignore-not-found
render k8s/migrate-job.yaml | kubectl apply -f -
kubectl -n mecanica wait --for=condition=complete job/api-migrate --timeout=5m

render k8s/deployment.yaml | kubectl apply -f -
kubectl apply -f k8s/service.yaml -f k8s/hpa.yaml
kubectl -n mecanica rollout status deployment/api --timeout=5m
```

Não execute `kubectl apply -f k8s/`: o comando inclui o `secret.example.yaml`, que pode sobrescrever credenciais reais com os marcadores, e ignora a ordem acima.

## Execução local

Requer Docker, kind, kubectl e openssl. O código da API é esperado em `../api.mecanica` (altere com `API_DIR`).

```bash
./local/up.sh         # cria ou atualiza
./local/up.sh down    # apaga o cluster e os dados
```

```bash
kubectl --context kind-mecanica -n mecanica port-forward svc/api 8080:80        # http://localhost:8080/docs
kubectl --context kind-mecanica -n mecanica port-forward svc/mailhog 8025:8025  # e-mails
```

Primeiro acesso: `admin@admin.com` / `Temporaria123`.

Diferenças em relação à produção: o PostgreSQL (volume de 1Gi) e o MailHog rodam no cluster, a imagem é construída localmente e não há HPA (uma réplica).

## Solução de problemas

| Sintoma | O que verificar |
| --- | --- |
| Pods `Running`, mas nunca `Ready` | `/ready` responde `503` se o banco estiver inacessível e `404` se a imagem for anterior à criação da rota: `kubectl -n mecanica describe pod -l app=api` |
| `CrashLoopBackOff` | `kubectl -n mecanica logs deploy/api --previous`: em geral, variável ausente ou banco inacessível |
| Falha na migração | `kubectl -n mecanica logs job/api-migrate` |
| HPA mostra `<unknown>` | O `metrics-server` não está instalado |

## Problemas conhecidos

1. **A meta de memória pode estar baixa demais.** 50% de 256Mi são 128Mi por pod. No teste local, a API passou disso somente com carga alta (veja [Capacidade](#capacidade)). Se o uso não cair depois do pico, o HPA fica em 4 réplicas. Confirme no cluster com `kubectl -n mecanica top pods`.
2. **Não há acesso externo.** Ainda falta um Ingress ou um Service `LoadBalancer` com TLS.
