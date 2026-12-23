set positional-arguments := true
set quiet := true
set shell := ['zsh', '-cu']

kubernetes_dir := source_directory() + '/../kubernetes'
bootstrap_dir := source_directory()
controller := `talosctl config info -o yaml | yq -e '.endpoints[0]'`
nodes := `talosctl config info -o yaml | yq -e '.nodes | join (" ")'`


[private]
default: talos kubernetes (kubeconfig "node") wait namespaces resources crds apps resources-late flux kubeconfig

[doc('Install Talos')]
talos:
    just log info "Running stage..." "stage" "$0"
    for n in {{ nodes }}; do \
      if ! op=$(just clusters k4 talos apply-node "$n" --insecure 2>&1); then \
        if [[ "$op" == *"certificate required"* ]]; then \
          just log info "Talos already configured, skipping apply of config" "stage" "$0" "node" "$n"; \
          continue; \
        fi; \
        just log fatal "Failed to apply Talos configuration" "stage" "$0" "node" "$n" "output" "$op"; \
      fi; \
    done

[doc('Install Kubernetes')]
kubernetes:
    just log info "Running stage..." "stage" "$0"
    until op=$(talosctl -n "{{ controller }}" bootstrap 2>&1 || true) && [[ "$op" == *"AlreadyExists"* ]]; do \
      just log info "Kubernetes bootstrap in progress. Retrying in 5 seconds..." "stage" "$0"; \
      sleep 5; \
    done

[doc('Fetch kubeconfig')]
kubeconfig lb="cilium":
    just log info "Running stage..." "stage" "$0"
    if ! talosctl kubeconfig -n "{{ controller }}" -f --force-context-name k4 {{ bootstrap_dir }}/kubeconfig.yaml; then \
      just log fatal "Failed to fetch kubeconfig" "stage" "$0"; \
    fi
    if [[ "{{ lb }}" != "cilium" ]]; then \
      if ! kubectl config set-cluster k4 --server "https://{{ controller }}:6443"; then \
        just log fatal "Failed to set kubectl cluster server address" "stage" "$0"; \
      fi; \
    fi

[doc('Wait for nodes to be not-ready')]
wait:
    just log info "Running stage..." "stage" "$0"
    # talosctl health -n "{{ controller }}"
    if ! kubectl wait nodes --for=condition=Ready=True --all --timeout=10s &>/dev/null; then \
      until kubectl wait nodes --for=condition=Ready=False --all --timeout=10s &>/dev/null; do \
        just log info "Nodes not available, waiting for nodes to be available. Retrying in 5 seconds..." "stage" "$0"; \
        sleep 5; \
      done; \
    fi

[doc('Apply Kubernetes namespaces')]
namespaces:
    just log info "Running stage..." "stage" "$0"
    find "{{ kubernetes_dir }}/apps" -mindepth 1 -maxdepth 1 -type d -printf "%f\n" | while IFS= read -r ns; do \
      if ! kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply --server-side -f -; then \
        just log fatal "Failed to apply namespace" "stage" "create_namespaces" "namespace" "$ns"; \
      fi; \
    done

[doc('Apply Kubernetes resources')]
resources:
    just log info "Running stage..." "stage" "$0"
    if ! sops decrypt "{{ bootstrap_dir }}/sops-age.sops.yaml" | kubectl apply --server-side -f -; then \
      just log fatal "Failed to apply resources" "stage" "$0"; \
    fi;

[doc('Apply Helmfile CRDs')]
crds:
    just log info "Running stage..." "stage" "$0"
    if ! helmfile -f "{{ bootstrap_dir }}/helmfile.d/00-crds.yaml" template -q | yq ea -e 'select(.kind == "CustomResourceDefinition")' | kubectl apply --server-side --field-manager bootstrap --force-conflicts -f -; then \
      just log fatal "Failed to apply crds" "stage" "$0"; \
    fi;

[doc('Apply Helmfile Apps')]
apps:
    just log info "Running stage..." "stage" "$0"
    if ! helmfile -f "{{ bootstrap_dir }}/helmfile.d/01-apps.yaml" sync --hide-notes; then \
      just log fatal "Failed to sync helmfile" "stage" "$0"; \
    fi;

[doc('Apply Helmfile Apps')]
resources-late:
    sops decrypt "{{ kubernetes_dir }}/components/sops/cluster-secrets.sops.yaml" | yq '.stringData.[] | key + "=" + . ' | while read p; do \
      export $p; \
    done; \
    yq '(.. | select(tag == "!!str")) |= envsubst' "{{ kubernetes_dir }}/apps/kube-system/cilium/cidr-group/lan.yaml" | kubectl apply -n kube-system -f -
    yq '(.. | select(tag == "!!str")) |= envsubst' "{{ kubernetes_dir }}/apps/kube-system/cilium/cidr-group/internet.yaml" | kubectl apply -n kube-system -f -
    kubectl apply -n kube-system -f "{{ kubernetes_dir }}/apps/kube-system/cilium/policies/allow-dns.yaml"
    kubectl apply -n kube-system -f "{{ kubernetes_dir }}/apps/kube-system/cilium/policies/cilium-health.yaml"
    kubectl apply -n kube-system -f "{{ kubernetes_dir }}/apps/kube-system/cilium/policies/host-firewall.yaml"
    kubectl apply -n flux-system -f "{{ kubernetes_dir }}/apps/flux-system/flux-instance/app/netpol.yaml"
    kubectl apply -n kube-system -f "{{ kubernetes_dir }}/apps/kube-system/coredns/app/netpol.yaml"
    kubectl apply -n kube-system -f "{{ kubernetes_dir }}/apps/kube-system/spegel/app/netpol.yaml"
    kubectl apply -f "{{ kubernetes_dir }}/apps/kube-system/cilium/policies/ingress/*.yaml" || true
    kubectl apply -f "{{ kubernetes_dir }}/apps/kube-system/cilium/policies/egress/*.yaml" || true

[doc('Apply Helmfile Flux')]
flux:
    just log info "Running stage..." "stage" "$0"
    sops decrypt "{{ kubernetes_dir }}/apps/flux-system/flux-instance/app/secret.sops.yaml" | kubectl apply -n flux-system --server-side -f -
    if ! helmfile -f "{{ bootstrap_dir }}/helmfile.d/02-flux.yaml" sync --hide-notes; then \
      just log fatal "Failed to sync helmfile" "stage" "$0"; \
    fi;
