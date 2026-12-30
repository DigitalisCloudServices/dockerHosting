# Known Complexity Issues

The following functions currently exceed complexity limits and should be refactored:

## Functions >30 lines (max 30)

Output of `make test-complexity` after the merge of 2026-12-30. The check reports only the first long function in each file, so a file can hold more.

- `setup.sh:46` - `show_help` (123 lines)
- `deploy-site.sh:183` - `_apply_env_file` (31 lines)
- `scripts/add-traefik-site.sh:148` - `main` (39 lines)
- `scripts/check-function-docs.sh:11` - `check_function_docs` (36 lines)
- `scripts/configure-observability-egress.sh:172` - `apply_ufw_rule` (61 lines)
- `scripts/install-observability.sh:98` - `validate_args` (43 lines)
- `scripts/install-traefik.sh:84` - `_migrate_one_site` (36 lines)
- `scripts/setup-aide.sh:88` - `base_aide_conf` (124 lines)
- `scripts/setup-auto-updates.sh:57` - `render_uu_conf` (81 lines)
- `scripts/setup-secret-scan.sh:44` - `install_gitleaks` (46 lines)
- `scripts/setup-ssl.sh:65` - `setup_renewal` (33 lines)
- `scripts/sync-traefik-backend-ca.sh:57` - `_parse_args` (39 lines)
- `scripts/update-traefik-port.sh:92` - `main` (33 lines)
- `lib/artifact-policy.sh:39` - `_channel_parse` (76 lines); also `_artifact_extract_path` (each one Python program) and `_artifact_verify`
- `lib/decrypt.sh:239` - `_verify_one` (31 lines)
- `lib/gcs.sh:15` - `_gcs_access_token_uncached` (47 lines)
- `lib/update-site-gateway-switch.sh:193` - `_gateway_up` (39 lines)
- `lib/update-site.sh:445` - `_download_artifact` (34 lines)

## Refactoring Recommendations

### Medium Priority

**`_gcs_access_token_uncached` (47 lines)** - Split JWT generation and token exchange into separate functions.

**`install_gitleaks` (46 lines)** - Extract architecture detection and checksum verification into helper functions.

### Low Priority

Functions 31-36 lines are borderline and can be addressed as part of natural maintenance.

## Running Quality Checks

```bash
# Run all quality checks (will fail on these known issues)
make test-all

# Run just required tests (passes)
make test

# Run individual quality checks
make test-complexity
make test-unused
make test-docs
```
