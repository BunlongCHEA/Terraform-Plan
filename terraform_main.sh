#!/usr/bin/env bash
# Usage:
#   ./terraform_main.sh <target> <command>
#
#   target:  digitalocean | gke | local
#   command: all | init | validate | plan | apply | output | destroy | test |
#            ansible | rancher | argocd | prometheus | grafana | logging | jenkins |
#            postgres | mongodb | redis | rabbitmq | cbs | cbs-delete |
#            install | uninstall | help
#
# Examples:
#   ./terraform_main.sh digitalocean all
#   ./terraform_main.sh gke rancher
#   ./terraform_main.sh local uninstall
# ==========================================================================
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'
print_header()  { echo -e "\n${CYAN}==========================================${NC}\n${CYAN}  $1${NC}\n${CYAN}==========================================${NC}\n"; }
print_success() { echo -e "${GREEN}✔ $1${NC}"; }
print_warning() { echo -e "${YELLOW}⚠ $1${NC}"; }
print_error()   { echo -e "${RED}✖ $1${NC}"; }
print_info()    { echo -e "${BLUE}ℹ $1${NC}"; }

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMMON_DIR="$ROOT_DIR/ansible-common"

TARGET="${1:-}"
COMMAND="${2:-help}"

case "$TARGET" in
  digitalocean|gke|local) ;;
  ""|help|-h|--help)
    cat <<EOF
Usage: $0 <target> <command>
  target:  digitalocean | gke | local
  command: all | init | validate | plan | apply | output | destroy | test |
           ansible | rancher | argocd | prometheus | grafana | logging | jenkins |
           postgres | mongodb | redis | rabbitmq | cbs | cbs-delete |
           install | uninstall | help
EOF
    exit 0
    ;;
  *)
    print_error "Unknown target: '$TARGET'"
    echo "Usage: $0 <digitalocean|gke|local> <command>"
    exit 1
    ;;
esac

TARGET_DIR="$ROOT_DIR/$TARGET"
[ -d "$TARGET_DIR" ] || { print_error "Target directory not found: $TARGET_DIR"; exit 1; }

INVENTORY="$TARGET_DIR/output/inventory.ini"
SERVER="os_servers"

# Shared, provider-agnostic assets
P_INSTALL="$COMMON_DIR/playbooks/install"
P_UNINSTALL="$COMMON_DIR/playbooks/uninstall"
P_CBS="$COMMON_DIR/playbooks/cbs"          # CBS namespaces + Jenkins deploy kubeconfigs (create / delete)
ARGOCD_DIR="$COMMON_DIR/argocd"
CERT_DIR="$COMMON_DIR/certificate"

# Check to run "all.yml" from each inside directory (Ex: ./digitalocean/group_vars) first, if not create, go back to common directory - ./ansible-common/group_vars
TARGET_GROUP_VARS="$TARGET_DIR/group_vars/all.yml"
COMMON_GROUP_VARS="$COMMON_DIR/group_vars/all.yml"

resolve_group_vars() {
  # Base extra-vars every playbook run needs. -e has the highest precedence in Ansible, so this cleanly overrides the "./argocd" / "./certificate"
  EXTRA_VARS=( -e "argocd_config_dir=$ARGOCD_DIR" -e "cert_templates_dir=$CERT_DIR" )

  if [ -f "$TARGET_GROUP_VARS" ]; then
    print_info "Using per-target values: $TARGET_GROUP_VARS"
    EXTRA_VARS+=( -e "@$TARGET_GROUP_VARS" )
  elif [ -f "$COMMON_GROUP_VARS" ]; then
    print_warning "$TARGET has no group_vars/all.yml — falling back to the shared ansible-common/group_vars/all.yml (same domain/email for every target)"
    EXTRA_VARS+=( -e "@$COMMON_GROUP_VARS" )
  else
    print_error "No group_vars found for $TARGET, and no shared ansible-common/group_vars/all.yml either."
    print_info "Either:"
    print_info "  cp ansible-common/group_vars/all.yml.example $TARGET_DIR/group_vars/all.yml   # per-target domain"
    print_info "  cp ansible-common/group_vars/all.yml.example ansible-common/group_vars/all.yml # one shared domain for all targets"
    print_info "...then fill in rancher_domain / admin_email before running this command."
    return 1
  fi
}

require_inventory() {
  if [ ! -f "$INVENTORY" ]; then
    print_error "Inventory not found: $INVENTORY"
    print_info "Run '$0 $TARGET apply' first"
    return 1
  fi
}

# run_playbook <name> <playbook> [extra ansible-playbook args, e.g. -e '{"k": "v"}']
run_playbook() {
  local name="$1" file="$2"
  shift 2
  require_inventory || return 1
  resolve_group_vars || return 1
  if [ ! -f "$file" ]; then
    print_error "Playbook not found: $file"
    return 1
  fi
  print_info "Running $name: $file"
  ansible-playbook -i "$INVENTORY" "$file" "${EXTRA_VARS[@]}" "$@"
  print_success "$name completed"
}

run_rancher() {
  require_inventory || return 1
  resolve_group_vars || return 1
 
  local rancher_single="$P_INSTALL/rancher.yml"
  local rancher_multi="$P_INSTALL/rancher_multi.yml"
  local host_count
  host_count=$(grep -c "ansible_host=" "$INVENTORY" 2>/dev/null || echo "0")
 
  echo "Select installation mode:"
  echo "  1) Single node, simple (rancher.yml, first server only, SQLite — can add workers, NOT more masters)"
  echo "  2) Cluster (rancher_multi.yml, all $host_count server(s), embedded etcd — works with 1 node, add nodes later)"
  read -p "Choice [1-2]: " install_mode
 
  case "$install_mode" in
    1)
      if [ ! -f "$rancher_single" ]; then print_error "Playbook not found: $rancher_single"; return 1; fi
      print_info "Installing Rancher on first server only: $rancher_single"
      ansible-playbook -i "$INVENTORY" "$rancher_single" --limit "${SERVER}[0]" "${EXTRA_VARS[@]}"
      ;;
    2)
      if [ ! -f "$rancher_multi" ]; then print_error "Playbook not found: $rancher_multi"; return 1; fi
      print_info "Installing Rancher multi-node cluster (all $host_count servers): $rancher_multi"
      ansible-playbook -i "$INVENTORY" "$rancher_multi" "${EXTRA_VARS[@]}"
      ;;
    *)
      print_warning "Invalid choice — defaulting to single node"
      if [ ! -f "$rancher_single" ]; then print_error "Playbook not found: $rancher_single"; return 1; fi
      ansible-playbook -i "$INVENTORY" "$rancher_single" --limit "${SERVER}[0]" "${EXTRA_VARS[@]}"
      ;;
  esac
  print_success "Rancher installation completed"
}

# ---- Terraform lifecycle: always executed from inside TARGET_DIR, so
#      variable.tf / terraform.tfvars / templates/*.tftpl resolve exactly
#      as they do. ----
tf() { ( cd "$TARGET_DIR" && terraform "$@" ); }

create_directories() {
  print_header "Creating Directories ($TARGET)"
  mkdir -p "$TARGET_DIR/output" "$TARGET_DIR/rancher"
  print_success "output/, rancher/ ready under $TARGET/"
}

terraform_init()     { print_header "terraform init ($TARGET)";     tf init -upgrade; print_success "Initialized"; }
terraform_validate() { print_header "terraform validate ($TARGET)"; tf validate;      print_success "Valid"; }
terraform_plan()     { print_header "terraform plan ($TARGET)";     tf plan;          print_success "Plan complete"; }
terraform_apply()    { print_header "terraform apply ($TARGET)";    tf apply -auto-approve; print_success "Apply complete"; }
terraform_output()   { print_header "terraform output ($TARGET)";   tf output; }
 
terraform_destroy() {
  print_header "terraform destroy ($TARGET)"
  print_warning "This will destroy all Terraform-managed resources for $TARGET!"
  if [ "$TARGET" = "local" ]; then
    print_info "local: only removes generated local files (inventory, output/) — your physical hosts are never touched."
  fi
  read -p "Are you sure? (yes/no): " confirm
  if [ "$confirm" = "yes" ]; then
    tf destroy -auto-approve
    print_success "Destroyed"
  else
    print_info "Cancelled"
  fi
}
 
test_ansible() {
  print_header "Ansible connectivity test ($TARGET)"
  require_inventory || return 1
  ansible -i "$INVENTORY" "$SERVER" -m ping
  print_success "Connectivity test completed"
}

# ---- Monitoring sub-menus (option 4 install / option 1 uninstall) ----
install_monitoring_menu() {
  echo "Select monitoring component:"
  echo "  1) Prometheus only         (prometheus.yml — metrics, node-exporter, Alertmanager)"
  echo "  2) Grafana stack only      (grafana.yml — Grafana, Loki, Tempo, Alloy)"
  echo "  3) Both (Prometheus first, then Grafana stack)"
  echo "  4) Back"
  read -p "Enter choice: " m
  case "$m" in
    1) run_playbook "Install Prometheus"    "$P_INSTALL/prometheus.yml" ;;
    2) run_playbook "Install Grafana stack" "$P_INSTALL/grafana.yml" ;;
    3) run_playbook "Install Prometheus"    "$P_INSTALL/prometheus.yml"
       run_playbook "Install Grafana stack" "$P_INSTALL/grafana.yml" ;;
    4) return 0 ;;
    *) print_error "Invalid choice" ;;
  esac
}

uninstall_monitoring_menu() {
  echo "Select monitoring component to uninstall:"
  echo "  1) Prometheus only         (namespace monitoring + monitoring.coreos.com CRDs)"
  echo "  2) Grafana stack only      (namespace grafana — Grafana, Loki, Tempo, Alloy data)"
  echo "  3) Both"
  echo "  4) Back"
  read -p "Enter choice: " m
  case "$m" in
    1) run_playbook "Uninstall Prometheus"    "$P_UNINSTALL/prometheus.yml" ;;
    2) run_playbook "Uninstall Grafana stack" "$P_UNINSTALL/grafana.yml" ;;
    3) run_playbook "Uninstall Grafana stack" "$P_UNINSTALL/grafana.yml"
       run_playbook "Uninstall Prometheus"    "$P_UNINSTALL/prometheus.yml" ;;
    4) return 0 ;;
    *) print_error "Invalid choice" ;;
  esac
}

# ---- Database sub-menus (option 7 install / option 7 uninstall) ----
# Shared PostgreSQL / MongoDB / Redis / RabbitMQ in K3s namespace "databases" (admin user only).
install_databases_menu() {
  echo "Select database:"
  echo "  1) PostgreSQL   (postgres.yml)"
  echo "  2) MongoDB      (mongodb.yml)"
  echo "  3) Redis        (redis.yml)"
  echo "  4) RabbitMQ     (rabbitmq.yml, with management UI)"
  echo "  5) All four"
  echo "  6) Back"
  read -r -p "Enter choice [1-6]: " c
  case $c in
    1) run_playbook "Install PostgreSQL" "$P_INSTALL/postgres.yml" ;;
    2) run_playbook "Install MongoDB"    "$P_INSTALL/mongodb.yml" ;;
    3) run_playbook "Install Redis"      "$P_INSTALL/redis.yml" ;;
    4) run_playbook "Install RabbitMQ"   "$P_INSTALL/rabbitmq.yml" ;;
    5) run_playbook "Install PostgreSQL" "$P_INSTALL/postgres.yml"
       run_playbook "Install MongoDB"    "$P_INSTALL/mongodb.yml"
       run_playbook "Install Redis"      "$P_INSTALL/redis.yml"
       run_playbook "Install RabbitMQ"   "$P_INSTALL/rabbitmq.yml" ;;
    6) return 0 ;;
    *) print_error "Invalid choice" ;;
  esac
}

uninstall_databases_menu() {
  echo "Select database to uninstall (DELETES its data, asks to confirm):"
  echo "  1) PostgreSQL"
  echo "  2) MongoDB"
  echo "  3) Redis"
  echo "  4) RabbitMQ"
  echo "  5) Back"
  read -r -p "Enter choice [1-5]: " c
  case $c in
    1) run_playbook "Uninstall PostgreSQL" "$P_UNINSTALL/postgres.yml" ;;
    2) run_playbook "Uninstall MongoDB"    "$P_UNINSTALL/mongodb.yml" ;;
    3) run_playbook "Uninstall Redis"      "$P_UNINSTALL/redis.yml" ;;
    4) run_playbook "Uninstall RabbitMQ"   "$P_UNINSTALL/rabbitmq.yml" ;;
    5) return 0 ;;
    *) print_error "Invalid choice" ;;
  esac
}
 
# ---- CBS namespaces sub-menus (install option 8 / uninstall option 8) ----
# Namespaces cbs-uat / cbs-prod + ServiceAccount cbs-deployer + deploy kubeconfigs
# (<target>/output/jenkins/kubeconfig-cbs-*). Independent of the Jenkins install.
install_cbs_menu() {
  echo "CBS namespaces + Jenkins deploy kubeconfigs:"
  echo "  1) Create / repair cbs-uat + cbs-prod and write kubeconfigs (safe to re-run, tokens kept)"
  echo "  2) Rotate deploy tokens (new kubeconfigs — the current Jenkins credentials stop working)"
  echo "  3) Back"
  read -r -p "Enter choice [1-3]: " c
  case $c in
    1) run_playbook "CBS namespaces" "$P_CBS/create.yml" ;;
    2) print_warning "After this, Update kubeconfig-cbs-uat / kubeconfig-cbs-prod in Jenkins or deploys fail (401)."
       read -r -p "Type 'yes' to rotate: " confirm
       if [ "$confirm" = "yes" ]; then
         run_playbook "CBS namespaces (rotate tokens)" "$P_CBS/create.yml" -e cbs_rotate_tokens=true
       else
         print_info "Cancelled"
       fi ;;
    3) return 0 ;;
    *) print_error "Invalid choice" ;;
  esac
}

uninstall_cbs_menu() {
  echo "Delete CBS namespace(s) — app, secrets, deploy kubeconfig (asks to confirm):"
  echo "  1) cbs-uat only"
  echo "  2) cbs-prod only   (also deletes the pre-deploy DB backups PVC)"
  echo "  3) Both"
  echo "  4) Back"
  read -r -p "Enter choice [1-4]: " c
  case $c in
    1) run_playbook "Delete cbs-uat"  "$P_CBS/delete.yml" -e '{"cbs_namespaces": ["cbs-uat"]}' ;;
    2) run_playbook "Delete cbs-prod" "$P_CBS/delete.yml" -e '{"cbs_namespaces": ["cbs-prod"]}' ;;
    3) run_playbook "Delete cbs-uat + cbs-prod" "$P_CBS/delete.yml" ;;
    4) return 0 ;;
    *) print_error "Invalid choice" ;;
  esac
}

install_menu() {
  echo "Select installation option:"
  echo "  1) Ansible (Python3, pip, Ansible)"
  echo "  2) Rancher (K3s, Helm, cert-manager, Rancher Server)"
  echo "  3) ArgoCD"
  echo "  4) Monitoring (Prometheus / Grafana stack) ->"
  echo "  5) Logging (Elasticsearch + Kibana + Alloy/Fluent Bit shipper)"
  echo "  6) Jenkins (controller on first host, build agents as Pods on the others)"
  echo "  7) Databases (PostgreSQL / MongoDB / Redis / RabbitMQ) ->"
  echo "  8) CBS namespaces + Jenkins deploy kubeconfigs (cbs-uat / cbs-prod) ->"
  echo "  9) All of the above (1-5, without Jenkins / databases / CBS)"
  echo " 10) Skip"
  read -p "Enter choice: " c
  case "$c" in
    1) run_playbook "Install Ansible"       "$P_INSTALL/ansible.yml" ;;
    2) run_rancher ;;
    3) run_playbook "Install ArgoCD"        "$P_INSTALL/argocd.yml" ;;
    4) install_monitoring_menu ;;
    5) run_playbook "Install Logging"       "$P_INSTALL/logging.yml" ;;
    6) run_playbook "Install Jenkins"       "$P_INSTALL/jenkins.yml" ;;
    7) install_databases_menu ;;
    8) install_cbs_menu ;;
    9) run_playbook "Install Ansible"       "$P_INSTALL/ansible.yml"
       run_rancher
       run_playbook "Install ArgoCD"        "$P_INSTALL/argocd.yml"
       run_playbook "Install Prometheus"    "$P_INSTALL/prometheus.yml"
       # Logging before Grafana: grafana.yml switches Alloy -> Elasticsearch
       # on when it finds logging.yml's otel-collector.
       run_playbook "Install Logging"       "$P_INSTALL/logging.yml"
       run_playbook "Install Grafana stack" "$P_INSTALL/grafana.yml" ;;
   10) print_info "Skipping software installation" ;;
    *) print_error "Invalid choice" ;;
  esac
}
 
# Full wipe: no per-app uninstall. Removing K3s deletes every namespace,
# workload and local-path PVC at once; everything.yml also removes what lives
# outside K3s (Jenkins apt service, caches, helm/kubectl, access-info files).
uninstall_everything() {
  require_inventory || return 1
  local hosts
  hosts=$(awk '/^\[os_servers\]/{f=1;next} /^\[/{f=0} f && NF && $1 !~ /^#/ {print $1}' "$INVENTORY" | paste -sd ',' -)
  print_warning "This WIPES the whole K3s cluster on: ${hosts:-<none>}"
  print_warning "All apps, microservices, databases and PVC data are deleted. Jenkins controller is removed."
  print_info    "Not touched: cloudflared, Tailscale, OS packages."
  read -r -p "Keep Jenkins home /var/lib/jenkins (jobs, credentials)? [y/N]: " keep
  local keep_flag=false
  [[ "$keep" =~ ^[Yy]$ ]] && keep_flag=true
  read -r -p "Type the target name '$TARGET' to confirm: " confirm
  if [ "$confirm" != "$TARGET" ]; then
    print_info "Cancelled"
    return 0
  fi
  run_playbook "Uninstall EVERYTHING" "$P_UNINSTALL/everything.yml" -e "keep_jenkins_home=$keep_flag"
}

uninstall_menu() {
  print_header "Uninstall Menu ($TARGET)"
  echo "  1) Monitoring (Prometheus / Grafana stack) ->"
  echo "  2) Logging (Elasticsearch + Kibana + shipper, deletes ES data)"
  echo "  3) ArgoCD"
  echo "  4) Rancher & K3s (WARNING: removes entire cluster)"
  echo "  5) Everything (wipe K3s = ALL apps/microservices/data + Jenkins + local access-info)"
  echo "  6) Jenkins (controller + agent namespace; CBS namespaces untouched)"
  echo "  7) Databases ->"
  echo "  8) CBS namespaces (cbs-uat / cbs-prod) ->"
  echo "  9) Back"
  read -p "Enter choice: " c
  case "$c" in
    1) uninstall_monitoring_menu ;;
    2) run_playbook "Uninstall Logging"    "$P_UNINSTALL/logging.yml" ;;
    3) run_playbook "Uninstall ArgoCD"     "$P_UNINSTALL/argocd.yml" ;;
    4) print_warning "This removes the entire K3s cluster."
       read -p "Type 'yes' to confirm: " confirm
       [ "$confirm" = "yes" ] && run_playbook "Uninstall Rancher" "$P_UNINSTALL/rancher.yml" ;;
    5) uninstall_everything ;;
    6) run_playbook "Uninstall Jenkins"    "$P_UNINSTALL/jenkins.yml" ;;
    7) uninstall_databases_menu ;;
    8) uninstall_cbs_menu ;;
    9) return 0 ;;
    *) print_error "Invalid choice" ;;
  esac
}
 
run_all() {
  create_directories
  terraform_init
  terraform_validate
  terraform_plan
  read -p "Proceed with apply? (yes/no): " confirm
  if [ "$confirm" != "yes" ]; then
    print_info "Apply cancelled"
    exit 0
  fi
  terraform_apply
  terraform_output
  print_info "Waiting 30 seconds for the host to be ready..."
  sleep 30
  test_ansible
  install_menu
  print_header "Workflow Complete! ($TARGET)"
}
 
show_help() {
  cat <<EOF
Usage: $0 <target> <command>
 
  target:  digitalocean | gke | local
  command:
    all            Full workflow: init -> apply -> choose installation
    init           terraform init
    validate       terraform validate
    plan           terraform plan
    apply          terraform apply + output
    output         Show Terraform outputs
    destroy        Destroy target's resources
    test           Ansible connectivity check
    ansible        Install Python3/pip/Ansible on the host
    rancher        Install K3s + Rancher (prompts: single node vs multi-node)
    argocd         Install ArgoCD
    prometheus     Install Prometheus (kube-prometheus-stack, via ArgoCD)
    grafana        Install Grafana + Loki + Tempo + Alloy (via ArgoCD)
    logging        Install Elasticsearch + Kibana + log shipper (ECK, via ArgoCD)
    jenkins        Install Jenkins controller (first host) + K8s build agents (other hosts)
    postgres       Install PostgreSQL  (K3s namespace databases, admin user only)
    mongodb        Install MongoDB     (K3s namespace databases, admin user only)
    redis          Install Redis       (K3s namespace databases, admin password only)
    rabbitmq       Install RabbitMQ    (K3s namespace databases, admin user + UI)
    cbs            CBS namespaces cbs-uat/cbs-prod + Jenkins deploy kubeconfigs (create / repair / rotate)
    cbs-delete     Delete CBS namespace(s) (asks which one, then a typed confirmation)
    install        Show install menu
    uninstall      Show uninstall menu
    help           Show this help
 
Shared assets (used for every target):
  Playbooks:    ansible-common/playbooks/{install,uninstall,cbs}/
  ArgoCD:       ansible-common/argocd/
  Certificates: ansible-common/certificate/
 
Target-local assets (kept separate per target):
  variable.tf(.example), terraform.tfvars(.example), templates/*.tftpl,
  group_vars/all.yml (real rancher_domain / admin_email for this cluster)
 
Examples:
  $0 digitalocean all
  $0 gke rancher
  $0 local uninstall
EOF
}
 
print_header "Terraform-Plan — $TARGET"
print_info "Target dir: $TARGET_DIR"
print_info "Shared playbooks: $P_INSTALL"
 
case "$COMMAND" in
  all)        run_all ;;
  init)       create_directories; terraform_init ;;
  validate)   terraform_validate ;;
  plan)       terraform_plan ;;
  apply)      create_directories; terraform_apply; terraform_output ;;
  output)     terraform_output ;;
  destroy)    terraform_destroy ;;
  test)       test_ansible ;;
  ansible)    run_playbook "Install Ansible"    "$P_INSTALL/ansible.yml" ;;
  rancher)    run_rancher ;;
  argocd)     run_playbook "Install ArgoCD"     "$P_INSTALL/argocd.yml" ;;
  prometheus) run_playbook "Install Prometheus"    "$P_INSTALL/prometheus.yml" ;;
  grafana)    run_playbook "Install Grafana stack" "$P_INSTALL/grafana.yml" ;;
  logging)    run_playbook "Install Logging"       "$P_INSTALL/logging.yml" ;;
  jenkins)    run_playbook "Install Jenkins"       "$P_INSTALL/jenkins.yml" ;;
  postgres)   run_playbook "Install PostgreSQL"    "$P_INSTALL/postgres.yml" ;;
  mongodb)    run_playbook "Install MongoDB"       "$P_INSTALL/mongodb.yml" ;;
  redis)      run_playbook "Install Redis"         "$P_INSTALL/redis.yml" ;;
  rabbitmq)   run_playbook "Install RabbitMQ"      "$P_INSTALL/rabbitmq.yml" ;;
  cbs)        install_cbs_menu ;;
  cbs-delete) uninstall_cbs_menu ;;
  install)    install_menu ;;
  uninstall)  uninstall_menu ;;
  help|*)     show_help ;;
esac