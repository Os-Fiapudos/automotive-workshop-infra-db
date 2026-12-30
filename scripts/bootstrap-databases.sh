#!/usr/bin/env bash
# Creates, per environment, the database, the API user (owner, read-write) and the
# authentication function user (read-only: CONNECT + SELECT on customers only), with the
# passwords Terraform stored in Secrets Manager. Idempotent: re-running only re-syncs the
# passwords and grants. The schema itself is created by the API's migration Job.
#
# The RDS instance is private, so the SQL runs from a short-lived pod in the EKS cluster
# (Pod Security "restricted" compatible). The SQL and the master password travel in a
# temporary Kubernetes Secret — never on a command line or in a log — deleted on exit.
#
# Run it twice on a new environment: once after `terraform apply` (databases and users),
# and once after the API's first migration, so the function user gets SELECT on customers
# (the table does not exist before the migration).
#
#   scripts/bootstrap-databases.sh            # in-cluster (default)
#   scripts/bootstrap-databases.sh sql        # print the SQL with passwords masked
#
# Environment:
#   AWS_REGION            default us-east-1
#   EKS_CLUSTER_NAME      default automotive-workshop (ignored when KUBECONFIG is set)
#   KUBECONFIG            an existing kubeconfig to use instead of `aws eks update-kubeconfig`
#   ENVIRONMENTS          default "homologacao producao"
#   SECRET_PREFIX         default automotive-workshop
#   BOOTSTRAP_NAMESPACE   default default
set -euo pipefail

mode="${1:-run}"
region="${AWS_REGION:-us-east-1}"
prefix="${SECRET_PREFIX:-automotive-workshop}"
environments="${ENVIRONMENTS:-homologacao producao}"
namespace="${BOOTSTRAP_NAMESPACE:-default}"
image="postgres:16.15-alpine3.24@sha256:f4610795587492cd4fb887c2dc3de301b813278bb6f616992061141b5f15ac36"

die() { echo "bootstrap-databases: $*" >&2; exit 1; }

for tool in aws jq; do command -v "$tool" >/dev/null || die "$tool is required"; done

secret_json() {
  aws secretsmanager get-secret-value --region "$region" --secret-id "$1" \
    --query SecretString --output text || die "cannot read secret $1"
}

field() { jq -er --arg key "$2" '.[$key]' <<<"$1" || die "secret has no $2"; }

# Identifiers and passwords go into SQL literally: accept only the safe alphabet the
# Terraform stack generates, so nothing in a secret can change the statements.
safe_identifier() { [[ "$1" =~ ^[a-z_][a-z0-9_]{0,62}$ ]] || die "unsafe identifier: $1"; }
safe_password() { [[ "$1" =~ ^[A-Za-z0-9]{16,128}$ ]] || die "a generated password has an unexpected format"; }

master=$(secret_json "$prefix/rds/master")
master_user=$(field "$master" username)
safe_identifier "$master_user"

sql_for_environment() {
  local database=$1 app_user=$2 app_password=$3 lambda_user=$4 lambda_password=$5
  cat <<SQL
-- ===== $database =====
SELECT format('CREATE ROLE %I LOGIN', '$app_user')
  WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '$app_user') \gexec
ALTER ROLE $app_user WITH LOGIN NOCREATEDB NOCREATEROLE PASSWORD '$app_password';
SELECT format('CREATE ROLE %I LOGIN', '$lambda_user')
  WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '$lambda_user') \gexec
ALTER ROLE $lambda_user WITH LOGIN NOCREATEDB NOCREATEROLE PASSWORD '$lambda_password';
-- PostgreSQL 16: the master must be able to SET ROLE to a role to create a database owned
-- by it and to grant on its tables.
GRANT $app_user TO $master_user WITH SET TRUE, INHERIT FALSE;
SELECT format('CREATE DATABASE %I OWNER %I', '$database', '$app_user')
  WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = '$database') \gexec
SET ROLE $app_user;
REVOKE ALL ON DATABASE $database FROM PUBLIC;
GRANT CONNECT ON DATABASE $database TO $lambda_user;
GRANT CONNECT ON DATABASE $database TO $master_user;
RESET ROLE;
\connect $database
SET ROLE $app_user;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO $lambda_user;
DO \$\$
BEGIN
  IF to_regclass('public.customers') IS NOT NULL THEN
    EXECUTE 'GRANT SELECT ON public.customers TO $lambda_user';
  ELSE
    RAISE NOTICE 'customers does not exist yet: run this script again after the first migration';
  END IF;
END
\$\$;
RESET ROLE;
\connect postgres
SQL
}

build_sql() {
  local mask=$1 environment database_secret lambda_secret database app_user lambda_user app_password lambda_password
  echo '\set ON_ERROR_STOP on'
  for environment in $environments; do
    database_secret=$(secret_json "$prefix/$environment/database")
    lambda_secret=$(secret_json "$prefix/$environment/database-lambda")
    database=$(field "$database_secret" database)
    app_user=$(field "$database_secret" username)
    app_password=$(field "$database_secret" password)
    lambda_user=$(field "$lambda_secret" username)
    lambda_password=$(field "$lambda_secret" password)
    [ "$(field "$lambda_secret" database)" = "$database" ] || die "$environment: the two secrets name different databases"
    for identifier in "$database" "$app_user" "$lambda_user"; do safe_identifier "$identifier"; done
    safe_password "$app_password"; safe_password "$lambda_password"
    if [ "$mask" = yes ]; then app_password='********'; lambda_password='********'; fi
    sql_for_environment "$database" "$app_user" "$app_password" "$lambda_user" "$lambda_password"
  done
}

if [ "$mode" = sql ]; then
  build_sql yes
  exit 0
fi
[ "$mode" = run ] || die "unknown mode: $mode (run|sql)"

command -v kubectl >/dev/null || die "kubectl is required"
work=$(mktemp -d)
name="db-bootstrap-$(date +%s)"
cleanup() {
  kubectl delete pod "$name" -n "$namespace" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl delete secret "$name" -n "$namespace" --ignore-not-found >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

if [ -z "${KUBECONFIG:-}" ]; then
  export KUBECONFIG="$work/kubeconfig"
  aws eks update-kubeconfig --region "$region" --name "${EKS_CLUSTER_NAME:-automotive-workshop}" \
    --kubeconfig "$KUBECONFIG" >/dev/null || die "cannot get the cluster credentials"
fi

umask 077
build_sql no >"$work/bootstrap.sql"
# printf, not the jq output itself: its trailing newline would become part of PGPASSWORD.
master_password=$(field "$master" password)
printf '%s' "$master_password" >"$work/password"
unset master_password
master_host=$(field "$master" host)
master_port=$(field "$master" port)

kubectl create secret generic "$name" -n "$namespace" \
  --from-file=bootstrap.sql="$work/bootstrap.sql" --from-file=PGPASSWORD="$work/password" >/dev/null
rm -f "$work/bootstrap.sql" "$work/password"

kubectl apply -n "$namespace" -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $name
  labels: { app.kubernetes.io/name: db-bootstrap, app.kubernetes.io/part-of: automotive-workshop }
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 70
    runAsGroup: 70
    seccompProfile: { type: RuntimeDefault }
  containers:
    - name: psql
      image: $image
      command: ["psql", "--no-psqlrc", "--quiet", "--file=/bootstrap/bootstrap.sql"]
      env:
        - { name: PGHOST, value: "$master_host" }
        - { name: PGPORT, value: "$master_port" }
        - { name: PGUSER, value: "$master_user" }
        - { name: PGDATABASE, value: postgres }
        - { name: PGSSLMODE, value: require }
        - name: PGPASSWORD
          valueFrom: { secretKeyRef: { name: $name, key: PGPASSWORD } }
      volumeMounts:
        - { name: sql, mountPath: /bootstrap, readOnly: true }
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: { drop: ["ALL"] }
      resources:
        requests: { cpu: 50m, memory: 64Mi }
        limits: { cpu: 200m, memory: 128Mi }
  volumes:
    - name: sql
      secret: { secretName: $name, items: [{ key: bootstrap.sql, path: bootstrap.sql }] }
YAML

phase=""
for _ in $(seq 1 90); do
  phase=$(kubectl get pod "$name" -n "$namespace" -o jsonpath='{.status.phase}' 2>/dev/null || true)
  case "$phase" in Succeeded|Failed) break ;; esac
  sleep 2
done
kubectl logs "$name" -n "$namespace" 2>/dev/null || true
[ "$phase" = Succeeded ] || die "bootstrap pod ended as '${phase:-unknown}'"
echo "bootstrap-databases: done ($environments)"
