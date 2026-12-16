#!/usr/bin/env bash
# Batch-create ROSA HCP clusters: VPC (one terraform workspace per cluster) -> OIDC config -> KMS key -> cluster.
# Env overrides: REGION, AWS_PROFILE, CIDR_START_OCTET
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REGION="${REGION:-us-gov-west-1}"
export AWS_PROFILE="${AWS_PROFILE:-fedramp-devtest}"
CIDR_START_OCTET="${CIDR_START_OCTET:-3}"
SUBNET_AZS="[\"${REGION}a\", \"${REGION}b\", \"${REGION}c\"]"
SUMMARY_FILE="$SCRIPT_DIR/hcp-clusters-summary.txt"

NAME_RE='^[a-z][-a-z0-9]{0,13}[a-z0-9]$'
ACCOUNT_RE='^[0-9]{12}$'
ROLE_RE='^arn:aws[-a-z]*:iam::[0-9]{12}:role/.+'
VERSION_RE='^[0-9]+\.[0-9]+\.[0-9]+.*$'
CIDR_RE='^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})/([1-9][0-9]?)$'
# rosa's default pod and service networks (the script doesn't override them); machine CIDRs must not overlap.
RESERVED_CIDRS=(10.128.0.0/14 172.30.0.0/16)

tf() { terraform -chdir="$SCRIPT_DIR" "$@"; }
die() { echo "ERROR: $*" >&2; exit 1; }
step() { printf '\n==> [%s] %s\n' "$1" "$2"; }

# prompt VAR LABEL [DEFAULT] [REQUIRED=1] [REGEX] [HINT]
prompt() {
  local __var=$1 __label=$2 __def=${3:-} __req=${4:-1} __re=${5:-} __hint=${6:-} __in
  while :; do
    if [[ -n $__def ]]; then
      read -r -p "  $__label [$__def]: " __in
      __in=${__in:-$__def}
    else
      read -r -p "  $__label: " __in
    fi
    [[ $__in == none ]] && __in=""
    if [[ -z $__in ]]; then
      [[ $__req == 0 ]] && break
      echo "    (required)"
    elif [[ -n $__re && ! $__in =~ $__re ]]; then
      echo "    invalid: $__hint"
      __def=""
    else
      break
    fi
  done
  printf -v "$__var" '%s' "$__in"
}

workspace_exists() { tf workspace list | sed 's/^[* ]*//' | grep -qx "$1"; }

# Value of KEY in the latest summary record for cluster NAME; empty if none or "-".
prev_field() {
  local v
  [[ -f $SUMMARY_FILE ]] || return 0
  v=$(grep " name=$1 " "$SUMMARY_FILE" | tail -n 1 | sed -n "s/.* $2=\([^ ]*\).*/\1/p")
  [[ $v == - ]] || printf '%s' "$v"
}

# Prints why a cluster name can't be used; prints nothing if it's fine.
# An existing workspace is fine if a previous run recorded it, so the cluster can be resumed.
name_problem() {
  if ! [[ $1 =~ $NAME_RE ]]; then
    echo "name must be 2-15 chars, lowercase alphanumeric/hyphens, starting with a letter"
  elif [[ " ${NAMES[*]:-} " == *" $1 "* ]]; then
    echo "already used in this batch"
  elif workspace_exists "$1" && [[ -z $(prev_field "$1" cidr) ]]; then
    echo "terraform workspace '$1' exists but $(basename "$SUMMARY_FILE") has no record of it to resume from"
  elif rosa describe cluster -c "$1" --profile "$AWS_PROFILE" >/dev/null 2>&1; then
    echo "cluster '$1' already exists"
  fi
}

prompt_name() {
  local __var=$1 __n __err
  while :; do
    prompt __n "Cluster name"
    __err=$(name_problem "$__n")
    [[ -z $__err ]] && break
    echo "    $__err"
  done
  printf -v "$__var" '%s' "$__n"
}

trim() { local s=${1%$'\r'}; s=${s#"${s%%[![:space:]]*}"}; printf '%s' "${s%"${s##*[![:space:]]}"}"; }

# rosa --channel-group wants the bare group (eus, stable, ...), not a channel name like eus-4.22.
channel_group() { local c=${1:-stable}; [[ $c =~ ^(.+)-[0-9]+\.[0-9]+$ ]] && c=${BASH_REMATCH[1]}; printf '%s' "$c"; }

# Sets CR_START/CR_END (first/last address as integers) and CR_LEN (prefix) for IPv4 CIDR $1.
cidr_range() {
  local a b c d
  IFS=./ read -r a b c d CR_LEN <<<"$1"
  CR_LEN=$((10#$CR_LEN))
  CR_START=$(((10#$a << 24) | (10#$b << 16) | (10#$c << 8) | 10#$d))
  CR_END=$((CR_START + (1 << (32 - CR_LEN)) - 1))
}

int_to_ip() { printf '%d.%d.%d.%d' $(($1 >> 24 & 255)) $(($1 >> 16 & 255)) $(($1 >> 8 & 255)) $(($1 & 255)); }

# Prints why $1 can't be used as a VPC / machine CIDR; prints nothing if it's fine.
cidr_problem() {
  local o
  [[ $1 =~ $CIDR_RE ]] || { echo "invalid VPC CIDR '$1' (expected e.g. 10.5.0.0/16)"; return; }
  for o in "${BASH_REMATCH[@]:1:4}"; do
    ((10#$o <= 255)) || { echo "invalid VPC CIDR '$1' (octet out of range)"; return; }
  done
  cidr_range "$1"
  if ((CR_LEN < 16 || CR_LEN > 21)); then
    echo "VPC CIDR '$1' must be /16 to /21 (AWS max is /16; /21 is the smallest that fits 6 /24 subnets)"
  elif ((CR_START % (CR_END - CR_START + 1))); then
    echo "VPC CIDR '$1' has host bits set; did you mean $(int_to_ip $((CR_START & ~(CR_END - CR_START))))/$CR_LEN?"
  fi
}

# CIDRs that new VPCs must not overlap, with what holds each.
TAKEN_CIDRS=() TAKEN_BY=() TAKEN_START=() TAKEN_END=()
take() {
  cidr_range "$1"
  TAKEN_CIDRS+=("$1") TAKEN_BY+=("$2") TAKEN_START+=("$CR_START") TAKEN_END+=("$CR_END")
}

# Prints what CIDR $1 overlaps; prints nothing if it's free.
cidr_conflict() {
  local j
  cidr_range "$1"
  for ((j = 0; j < ${#TAKEN_CIDRS[@]}; j++)); do
    if ((CR_START <= TAKEN_END[j] && TAKEN_START[j] <= CR_END)); then
      echo "${TAKEN_BY[$j]} (${TAKEN_CIDRS[$j]})"
      return
    fi
  done
}

# CSV: name,version,channel_group,billing_account[,support_role_arn[,worker_role_arn[,vpc_cidr]]]
# Blank lines, lines starting with #, and a header row starting with "name" are skipped.
load_file() {
  local file=$1 lineno=0 errors=() line name version channel billing support worker cidr extra err
  [[ -r $file ]] || die "cannot read $file"
  while IFS= read -r line || [[ -n $line ]]; do
    ((lineno++))
    line=$(trim "$line")
    [[ -z $line || $line == \#* || $line == name,* ]] && continue
    IFS=, read -r name version channel billing support worker cidr extra <<<"$line"
    name=$(trim "$name") version=$(trim "$version") channel=$(trim "${channel:-}")
    billing=$(trim "${billing:-}") support=$(trim "${support:-}") worker=$(trim "${worker:-}")
    cidr=$(trim "${cidr:-}")
    channel=$(channel_group "$channel")

    err=$(name_problem "$name")
    [[ -n $err ]] && errors+=("line $lineno ($name): $err")
    [[ -n ${extra:-} ]] && errors+=("line $lineno ($name): too many columns")
    [[ $version =~ $VERSION_RE ]] || errors+=("line $lineno ($name): invalid OCP version '$version'")
    [[ $billing =~ $ACCOUNT_RE ]] || errors+=("line $lineno ($name): billing account must be a 12-digit AWS account ID")
    [[ -z $support || $support =~ $ROLE_RE ]] || errors+=("line $lineno ($name): invalid support role ARN")
    [[ -z $worker || $worker =~ $ROLE_RE ]] || errors+=("line $lineno ($name): invalid worker role ARN")
    if [[ -n $cidr ]]; then
      err=$(cidr_problem "$cidr")
      [[ -n $err ]] && errors+=("line $lineno ($name): $err")
    fi

    NAMES+=("$name") VERSIONS+=("$version") CHANNELS+=("$channel") BILLINGS+=("$billing")
    SUPPORT_ROLES+=("$support") WORKER_ROLES+=("$worker") CIDRS+=("$cidr")
  done <"$file"

  if ((${#errors[@]})); then
    printf '  %s\n' "${errors[@]}" >&2
    die "$file has ${#errors[@]} problem(s); nothing was created"
  fi
  ((${#NAMES[@]})) || die "$file contains no clusters"
}

usage() {
  cat <<EOF
Usage: $(basename "$0") [-f FILE]

  -f, --file FILE   Read clusters from a CSV file instead of prompting. One cluster per line:
                      name,version,channel_group,billing_account[,support_role_arn[,worker_role_arn[,vpc_cidr]]]
                    Empty channel_group defaults to "stable". vpc_cidr (/16 to /21) is used for both
                    the VPC and the cluster's machine CIDR; if empty, a free 10.x.0.0/16 is picked.
                    See clusters.sample.csv.

Env overrides: REGION (default us-gov-west-1), AWS_PROFILE (default fedramp-devtest),
  CIDR_START_OCTET (default 3: auto-picked CIDRs start at 10.3.0.0/16)
EOF
}

create_one() {
  local name=${NAMES[$1]} cidr=${CIDRS[$1]} plan="$SCRIPT_DIR/${NAMES[$1]}.tfplan" oidc_json
  R_SUBNETS="" R_OIDC=${PREV_OIDCS[$1]} R_KMS=${PREV_KMS[$1]}

  step "$name" "Creating VPC $cidr (terraform workspace '$name')"
  tf workspace select -or-create "$name" >/dev/null || return 1
  tf plan -input=false -out "$plan" \
    -var region="$REGION" \
    -var "subnet_azs=$SUBNET_AZS" \
    -var cluster_name="$name" \
    -var vpc_cidr="$cidr" \
    -var subnet_cidr_prefix=24 \
    -var private_subnets_only=false \
    -var single_az_only=false \
    -var single_nat_gateway=true || return 1
  tf apply -input=false "$plan" || return 1
  rm -f "$plan"
  # GovCloud HCP clusters are always private, so rosa rejects public subnets.
  R_SUBNETS=$(tf output -json cluster-private-subnets | jq -r 'join(",")') || return 1

  if [[ -n $R_OIDC ]]; then
    step "$name" "Reusing OIDC config $R_OIDC from previous run"
  else
    step "$name" "Creating managed OIDC config"
    oidc_json=$(rosa create oidc-config --mode auto --managed --profile "$AWS_PROFILE" --yes -o json) || return 1
    R_OIDC=$(jq -r '.id // empty' <<<"$oidc_json" 2>/dev/null)
    [[ -n $R_OIDC ]] || { echo "Could not parse OIDC config id from: $oidc_json" >&2; return 1; }
    echo "OIDC config id: $R_OIDC"
  fi

  if [[ -n $R_KMS ]]; then
    step "$name" "Reusing KMS key $R_KMS from previous run"
  else
    step "$name" "Creating KMS key"
    R_KMS=$(aws kms create-key --region "$REGION" \
      --description "$name ROSA Encryption Key" \
      --tags TagKey=red-hat,TagValue=true \
      --query KeyMetadata.Arn --output text) || return 1
    echo "KMS key: $R_KMS"
  fi

  step "$name" "Creating cluster (OCP ${VERSIONS[$1]}, channel ${CHANNELS[$1]})"
  local args=(create cluster
    --cluster-name "$name"
    --hosted-cp
    --version "${VERSIONS[$1]}"
    --sts
    --oidc-config-id "$R_OIDC"
    --subnet-ids "$R_SUBNETS"
    --region "$REGION"
    --mode auto
    --etcd-encryption-kms-arn "$R_KMS"
    --yes
    --machine-cidr "$cidr"
    --channel-group "${CHANNELS[$1]}"
    --billing-account "${BILLINGS[$1]}"
    --profile "$AWS_PROFILE")
  [[ -n ${SUPPORT_ROLES[$1]} ]] && args+=(--support-role-arn "${SUPPORT_ROLES[$1]}")
  [[ -n ${WORKER_ROLES[$1]} ]] && args+=(--worker-iam-role "${WORKER_ROLES[$1]}")
  rosa "${args[@]}"
}

INPUT_FILE=""
while (($#)); do
  case $1 in
    -f | --file) [[ -n ${2:-} ]] || die "$1 requires a file path"; INPUT_FILE=$2; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" ;;
  esac
done

# --- preflight ---
for cmd in terraform rosa aws jq; do
  command -v "$cmd" >/dev/null || die "$cmd not found in PATH"
done
echo "Region: $REGION | AWS profile: $AWS_PROFILE"
aws sts get-caller-identity --query Account --output text >/dev/null || die "AWS credentials for profile '$AWS_PROFILE' are not working"
rosa whoami --profile "$AWS_PROFILE" >/dev/null 2>&1 || die "rosa is not logged in (run rosa login)"
init_out=$(tf init -input=false 2>&1) || { echo "$init_out"; die "terraform init failed"; }

# --- collect input ---
NAMES=() VERSIONS=() CHANNELS=() BILLINGS=() SUPPORT_ROLES=() WORKER_ROLES=() CIDRS=()
if [[ -n $INPUT_FILE ]]; then
  echo "Reading clusters from $INPUT_FILE"
  load_file "$INPUT_FILE"
  COUNT=${#NAMES[@]}
else
  while :; do
    read -r -p "How many clusters do you want to create? " COUNT
    [[ $COUNT =~ ^[1-9][0-9]*$ ]] && break
  done

  version="" channel="stable" billing="" support="" worker=""
  for ((i = 0; i < COUNT; i++)); do
    printf '\nCluster %d of %d  (Enter keeps the [default]; type "none" to clear an optional value)\n' $((i + 1)) "$COUNT"
    prompt_name name
    prompt version "OCP version" "$version" 1 "$VERSION_RE" "e.g. 4.18.12"
    prompt channel "Channel group (e.g. stable, eus)" "$channel"
    channel=$(channel_group "$channel")
    prompt billing "Billing account ID" "$billing" 1 "$ACCOUNT_RE" "12-digit AWS account ID"
    prompt support "Support role ARN (optional)" "$support" 0 "$ROLE_RE" "IAM role ARN"
    prompt worker "Worker role ARN (optional)" "$worker" 0 "$ROLE_RE" "IAM role ARN"
    NAMES+=("$name") VERSIONS+=("$version") CHANNELS+=("$channel") BILLINGS+=("$billing")
    SUPPORT_ROLES+=("$support") WORKER_ROLES+=("$worker") CIDRS+=("")
  done
fi

# --- resume state from previous runs ---
PREV_OIDCS=() PREV_KMS=() RESUMING=() errors=()
for ((i = 0; i < COUNT; i++)); do
  PREV_OIDCS[i]="" PREV_KMS[i]="" RESUMING[i]=""
  workspace_exists "${NAMES[$i]}" || continue
  RESUMING[i]=1
  prev_cidr=$(prev_field "${NAMES[$i]}" cidr)
  if [[ -n ${CIDRS[$i]} && ${CIDRS[$i]} != "$prev_cidr" ]]; then
    errors+=("${NAMES[$i]}: requested VPC CIDR ${CIDRS[$i]} differs from $prev_cidr used by the existing workspace")
  fi
  CIDRS[i]=$prev_cidr
  PREV_OIDCS[i]=$(prev_field "${NAMES[$i]}" oidc)
  PREV_KMS[i]=$(prev_field "${NAMES[$i]}" kms)
done

# --- check requested CIDRs, then allocate the rest ---
for c in "${RESERVED_CIDRS[@]}"; do take "$c" "rosa's default pod/service network"; done
vpc_cidrs=$(aws ec2 describe-vpcs --region "$REGION" \
  --query 'Vpcs[].CidrBlockAssociationSet[].CidrBlock' --output text) || die "could not list existing VPCs"
for c in $vpc_cidrs; do
  [[ $c =~ $CIDR_RE ]] && take "$c" "an existing VPC"
done
# Resumed clusters keep their CIDR (their VPC may already be in the list above).
for ((i = 0; i < COUNT; i++)); do
  [[ -n ${RESUMING[$i]} ]] && take "${CIDRS[$i]}" "cluster ${NAMES[$i]}"
done
for ((i = 0; i < COUNT; i++)); do
  [[ -n ${RESUMING[$i]} || -z ${CIDRS[$i]} ]] && continue
  conflict=$(cidr_conflict "${CIDRS[$i]}")
  [[ -n $conflict ]] && errors+=("${NAMES[$i]}: VPC CIDR ${CIDRS[$i]} overlaps $conflict")
  take "${CIDRS[$i]}" "cluster ${NAMES[$i]}"
done
if ((${#errors[@]})); then
  printf '  %s\n' "${errors[@]}" >&2
  die "${#errors[@]} CIDR problem(s); nothing was created"
fi

next=$CIDR_START_OCTET
for ((i = 0; i < COUNT; i++)); do
  [[ -n ${CIDRS[$i]} ]] && continue
  while ((next <= 255)) && [[ -n $(cidr_conflict "10.$next.0.0/16") ]]; do ((next++)); done
  ((next <= 255)) || die "no free 10.x.0.0/16 CIDRs left"
  CIDRS[i]="10.$next.0.0/16"
  take "${CIDRS[$i]}" "cluster ${NAMES[$i]}"
  ((next++))
done

# --- confirm ---
printf '\n%-16s %-14s %-10s %-14s %-14s %-8s %-8s %s\n' NAME VERSION CHANNEL BILLING CIDR SUPPORT WORKER RESUME
for ((i = 0; i < COUNT; i++)); do
  resume="-"
  [[ -n ${RESUMING[$i]} ]] && resume="vpc${PREV_OIDCS[$i]:+,oidc}${PREV_KMS[$i]:+,kms}"
  printf '%-16s %-14s %-10s %-14s %-14s %-8s %-8s %s\n' "${NAMES[$i]}" "${VERSIONS[$i]}" "${CHANNELS[$i]}" \
    "${BILLINGS[$i]}" "${CIDRS[$i]}" "${SUPPORT_ROLES[$i]:+yes}" "${WORKER_ROLES[$i]:+yes}" "$resume"
done
read -r -p $'\nProceed? [y/N] ' ok
[[ $ok =~ ^[Yy]$ ]] || exit 0

trap 'tf workspace select default >/dev/null 2>&1' EXIT

# --- create ---
FAILED=()
for ((i = 0; i < COUNT; i++)); do
  if create_one "$i"; then status=OK; else status=FAILED; FAILED+=("${NAMES[$i]}"); fi
  printf '%s %s name=%s version=%s channel=%s cidr=%s workspace=%s oidc=%s kms=%s subnets=%s\n' \
    "$(date -u +%FT%TZ)" "$status" "${NAMES[$i]}" "${VERSIONS[$i]}" "${CHANNELS[$i]}" "${CIDRS[$i]}" \
    "${NAMES[$i]}" "${R_OIDC:--}" "${R_KMS:--}" "${R_SUBNETS:--}" >>"$SUMMARY_FILE"
done

echo
echo "Done. Details appended to $SUMMARY_FILE"
if ((${#FAILED[@]})); then
  echo "FAILED: ${FAILED[*]} (any partially created resources are listed in the summary file)"
  exit 1
fi
echo "Watch installs with: rosa logs install -c <name> --watch"
