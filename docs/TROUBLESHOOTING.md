# Troubleshooting

Errors and fixes for [FIRST-TIME-SETUP.md](FIRST-TIME-SETUP.md). Steps are named as in that guide (Step P.N).

| Symptom | Check |
|---|---|
| `Token has expired` from an AWS setup script | Your Identity Center session ended. Run `aws sso login --profile fleet`, then re-run the script |
| `this is an AWS bootstrap step: run it on the administrator workstation` | You ran a `1_…sh`–`8_…sh` script on the management station. Run it on the workstation |
| `install.sh` warns that Roles Anywhere ARNs are not set | Expected on the first run with `CRED_MODE=rolesanywhere`. Continue with Step 4.5 |
| `iotctl: … is not a member of iot-management` | `id` shows your groups. Log out and in after being added |
| `iotctl: refusing to run with stored AWS keys` | Remove the key files from `/var/lib/iot-fleet/.aws`. The management station uses its instance profile or Roles Anywhere |
| Step 3.3 or 3.10: `is the Organization's management account` | The `fleet` profile signs in to the management account. Re-run `workstation/2_configure_credentials.sh` (delete the `fleet` profile from `~/.aws/config` first) and choose the fleet account, then re-run `workstation/3_create_folder-n-environment.sh` (Step 3.3). `workstation/env.sh` looks the account up each time it's sourced, so it needn't be regenerated |
| Step 3.3 or 3.10: `is not in an AWS Organization` | Create the Organization and the fleet member account first ([Part 2](FIRST-TIME-SETUP.md#part-2-aws-console-setup-by-hand)) |
| `workstation/setup-org.sh`: `Identity Center group(s) missing` | Create the groups with exactly those names in the IAM Identity Center console ([Step 2.5](FIRST-TIME-SETUP.md#step-25-create-the-groups)), then re-run |
| `workstation/setup-org.sh`: `cannot use the fleet-org profile` or `not the management account` | Run `workstation/2_configure_credentials.sh --org` and choose the management account with `IoTFleetOrgAdministrator` |
| `workstation/setup-org.sh`: `cannot tell the IAM Identity Center region` | Run it as `IDC_REGION=<region> workstation/setup-org.sh --alert-email <address>` |
| No alert emails arrive | Confirm the subscription email for each region and account (SNS sends one per topic). Re-running `workstation/setup-org.sh` should produce an Identity Center alert to test with |
| A bootstrap script fails with `AccessDenied` or `ForbiddenException` after Step 5.4 | Expected without an active TEAM request. See [When you need administrator access again](FIRST-TIME-SETUP.md#when-you-need-administrator-access-again) |
| An administrator's deployment, certificate or tunnel call fails with an explicit deny from a service control policy | Expected: `IoTFleetGuardrails` lets only the management station do these. Use `iotctl` |
