# Upload the server VM qcow2 to the GitLab Generic Package Registry.
#
# Cloud deployment (after download):
#   • OpenStack / Hetzner / Proxmox: import the qcow2, boot an instance, cloud-init
#     provisions network, SSH keys, and resizes the root filesystem.
#   • AWS: import-snapshot (convert to raw first) or use ec2-import-image.
#   • GCP: gcloud compute images import.
#   • Azure: az image create from VHD (convert format if needed).
#
# Example (OpenStack):
#   openstack image create server-vm \
#     --disk-format qcow2 --container-format bare \
#     --file server-vm.qcow2 \
#     --property hw_qemu_guest_agent=yes
#
push_server_vm_image() {
  local result_dir="$1"
  local tag="$2"
  local image_file name

  shopt -s nullglob
  for image_file in "$result_dir"/*.qcow2 "$result_dir"/*/*.qcow2; do
    break
  done
  shopt -u nullglob
  [ -n "$image_file" ] || {
    echo "ERROR: no .qcow2 file under $result_dir" >&2
    return 1
  }

  name="$(basename "$image_file")"
  [ -n "${CI_API_V4_URL:-}" ] && [ -n "${CI_PROJECT_ID:-}" ] || {
    echo "ERROR: push_server_vm_image requires GitLab CI (CI_API_V4_URL, CI_PROJECT_ID)" >&2
    return 1
  }

  local url="${CI_API_V4_URL}/projects/${CI_PROJECT_ID}/packages/generic/server-vm/${tag}/${name}"
  echo "Uploading $image_file to $url"
  curl --fail --location --header "JOB-TOKEN: ${CI_JOB_TOKEN}" \
    --upload-file "$image_file" "$url"
}
