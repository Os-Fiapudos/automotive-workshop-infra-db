# automotive-workshop-infra-db

Banco de dados gerenciado da API da oficina (Fase 3 — Tech Challenge 13SOAT), em Terraform,
no AWS Academy Learner Lab (D1).

Uma instância **RDS PostgreSQL 16** (`db.t3.micro`) com **um banco por ambiente** (D7):
`automotive_workshop_hml` e `automotive_workshop_prd`. O schema é criado pelas migrations da
API (Job de migração do deploy — D12: não há migração de dados da Fase 2). A justificativa
do banco e o diagrama ER estão em `docs/architecture/banco-de-dados.md` do repositório da API.

## Diagrama

```mermaid
flowchart LR
    subgraph vpc["VPC (do infra-k8s) — subnets privadas"]
        nodes["nós do EKS<br/>(SG do cluster)"]
        fn["Lambda de autenticação<br/>(SG criado aqui)"]
        rds[("RDS PostgreSQL 16<br/>automotive_workshop_hml<br/>automotive_workshop_prd")]
    end
    sm["Secrets Manager<br/>rds/master · &lt;env&gt;/database · &lt;env&gt;/database-lambda"]
    nodes -- "5432, TLS<br/>workshop_&lt;env&gt;" --> rds
    fn -- "5432, TLS<br/>lambda_auth_&lt;env&gt; (SELECT customers)" --> rds
    boot["scripts/bootstrap-databases.sh<br/>(pod efêmero no EKS)"] -- "master" --> rds
    sm -.-> boot
```

## O que é criado

| Recurso | Detalhe |
|---|---|
| `aws_db_instance` | PostgreSQL 16, privado (`publicly_accessible = false`), armazenamento criptografado, backup de 1 dia, `rds.force_ssl = 1` |
| Security groups | banco: 5432 só a partir dos nós do EKS e da função de autenticação; função: saída só para o banco e HTTPS (Secrets Manager via NAT) |
| Secrets Manager | `automotive-workshop/rds/master` (só para o bootstrap), `automotive-workshop/<env>/database` (`DATABASE_URL` da API, lido por `scripts/deploy.sh`) e `automotive-workshop/<env>/database-lambda` (usuário somente leitura da função) |

Usuários por ambiente, criados por `scripts/bootstrap-databases.sh`:

| Usuário | Permissões |
|---|---|
| `workshop_<hml|prd>` | dono do banco do ambiente (as migrations rodam com ele) |
| `lambda_auth_<hml|prd>` | `CONNECT` no banco do ambiente e `SELECT` só em `customers` |

Nenhum usuário de um ambiente conecta no banco do outro (`REVOKE ALL … FROM PUBLIC`).

## Ordem

```
infra-k8s/cluster → infra-db (apply + bootstrap) → lambda-auth → infra-k8s/edge → deploy da API
                                                 ↘ bootstrap de novo depois da 1ª migração
```

O bootstrap roda **duas vezes** num ambiente novo: depois do `apply` (bancos e usuários) e
depois da primeira migração da API (o `GRANT SELECT ON customers` precisa da tabela). É
idempotente: rodar de novo só ressincroniza senhas e permissões.

## Uso local

```bash
# TF_STATE_BUCKET é opcional: sem ele, o bucket da conta criado pelo infra-k8s
scripts/tf.sh plan
scripts/tf.sh apply
scripts/bootstrap-databases.sh sql   # mostra o SQL com as senhas mascaradas
scripts/bootstrap-databases.sh       # executa num pod temporário do EKS
```

O bootstrap usa um pod efêmero (`postgres:16.15-alpine3.24`, por digest, compatível com Pod
Security `restricted`) no namespace `default`, porque o RDS é privado. O SQL e a senha do
master vão num Secret temporário do Kubernetes, apagado ao final — nunca na linha de comando
nem no log.

## CI (`.github/workflows/ci.yml`)

- Todo push/PR: `fmt -check`, `validate`, `shellcheck`.
- Com `CLOUD_DEPLOY_ENABLED=true`: push ou execução manual na `main` → `apply` + bootstrap
  (o Environment `producao` só aceita a `main`).
- Configuração: Environment `producao` com `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`,
  `AWS_SESSION_TOKEN`; variáveis `CLOUD_DEPLOY_ENABLED`, `AWS_REGION`,
  `EKS_CLUSTER_NAME` e, opcional, `TF_STATE_BUCKET`. O primeiro deploy completo é feito pelo
  `scripts/first-deploy.sh` do `automotive-workshop-infra-k8s`.

## Validado localmente

- `terraform fmt`/`validate` (Terraform 1.16.6), `shellcheck` 0.11.0, `actionlint`.
- O SQL do bootstrap contra um PostgreSQL 16 descartável com um master **sem superuser**
  (como o `rds_superuser`): duas execuções seguidas sem erro, as migrations da API aplicadas
  com o usuário do ambiente, o usuário da função lendo `customers` com a mesma consulta da
  Lambda e recebendo `permission denied` em `vehicles` e em `UPDATE`, e nenhum usuário
  conectando no banco do outro ambiente.
- **Nada foi aplicado na AWS.**
