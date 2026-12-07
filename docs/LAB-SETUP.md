# Lab setup: resetting for a fresh install

Use this document to wipe a lab or test installation and start again from [FIRST-TIME-SETUP.md](FIRST-TIME-SETUP.md): a new administrator workstation, a new management station, clean AWS accounts and reflashed Pis.

**Use this only for a lab.** Everything here is destructive: it deletes device identities, the APRS data and the audit trail. Nothing can be recovered afterwards, and every Pi has to be reflashed and enrolled again. If you want to keep the APRS data, download it from `iot-fleet-data-<account>` before you start.

## What a fresh start means

| Where | Reset by | Section |
|---|---|---|
| Administrator workstation | a new VM, or clearing the old one's AWS profiles and local state | [Workstation](#administrator-workstation) |
| Management station | a new VM. Destroy the old one's disk: it holds the CA keys and the SSH key that old Pi images trust | [Management station](#management-station) |
| Pis and SD cards | reflashing every card with a new image | [Pis and SD cards](#pis-and-sd-cards) |
| AWS, fleet resources | deleting everything steps 4–9 and the management station created, wherever they live | [Remove the fleet's AWS resources](#remove-the-fleets-aws-resources) |
| AWS, Organization level | undoing `workstation/setup-org.sh`, and TEAM's uninstall | [Organization-level resources](#organization-level-resources) |

Do the AWS part **before** you retire the old workstation if you can: it already has a signed-in profile for the old account. Otherwise, configure a profile for it on the new workstation first ([Sign in to the old account](#sign-in-to-the-old-account)).

## Which situation you're in

**A. Moving from the old single-account layout** (before `workstation/setup-org.sh` existed). The fleet's resources live in one AWS account, the one IAM Identity Center is enabled in. That account becomes the Organization's **management account**, so every fleet resource in it must go. Do:
1. [Remove the fleet's AWS resources](#remove-the-fleets-aws-resources) in that account, including the access controls if you ran an earlier step 9.
2. [Prepare the old account as the management account](#prepare-the-old-account-as-the-management-account).
3. Continue with the [step 2 prerequisites](FIRST-TIME-SETUP.md#step-2-workstation2_configure_credentialssh-then-workstation2_configure_credentialssh---org): create the fleet and TEAM member accounts, then the rest.

**B. Resetting the current multi-account layout.** Keep the Organization, Identity Center and the member accounts. Do:
1. [Remove the fleet's AWS resources](#remove-the-fleets-aws-resources) in the **fleet account**. Clean it in place rather than closing it ([why](#closing-the-fleet-account-instead)).
2. Optionally undo the [Organization-level resources](#organization-level-resources). Re-running `workstation/setup-org.sh` is safe, so you only need to remove them if you're changing their design or tearing everything down.
3. Continue with [step 3](FIRST-TIME-SETUP.md#step-3-workstation3_create_folder-n-environmentsh).

The project's first versions (the numbered scripts up to `22_…sh`) also created fleet provisioning, claim certificate and Systems Manager resources. The steps below remove those too. Skip any command whose resource doesn't exist.

## Sign in to the old account

From a workstation with the AWS CLI (step 1), make a profile for the account that holds the fleet's resources, and use it for everything in the next section. A separate name keeps it apart from the new `fleet` and `fleet-org` profiles:

```bash
aws configure sso --profile fleet-old       # choose the account and AdministratorAccess
export AWS_PROFILE=fleet-old
export AWS_REGION=us-east-1                # the fleet region (AWS_REGION in the old env.sh)
ACCT="$(aws sts get-caller-identity --query Account --output text)"; echo "$ACCT"
```

Check that the account number shown is the one you mean to wipe.

## Take an inventory first

These commands only read. Run them, and check that everything listed belongs to the fleet before you delete anything. The deletion loops below act on **every** thing, certificate, core device, private component, hybrid node and `/aws/greengrass` log group in the region. If the account holds anything else of that kind, filter the loops by name instead.

```bash
aws greengrassv2 list-deployments --history-filter ALL --query 'deployments[].[deploymentId,deploymentStatus,targetArn]' --output text
aws greengrassv2 list-core-devices --query 'coreDevices[].coreDeviceThingName' --output text
aws greengrassv2 list-components --scope PRIVATE --query 'components[].componentName' --output text
aws iot list-things --query 'things[].thingName' --output text
aws iot list-certificates --query 'certificates[].[certificateId,status]' --output text
aws iot list-policies --query 'policies[].policyName' --output text
aws iot list-role-aliases --output text
aws iot list-thing-groups --query 'thingGroups[].groupName' --output text
aws iot list-provisioning-templates --query 'templates[].templateName' --output text
aws iot list-jobs --query 'jobs[].[jobId,status]' --output text
aws iotsecuretunneling list-tunnels --query 'tunnelSummaries[].[tunnelId,status]' --output text
aws rolesanywhere list-trust-anchors --query 'trustAnchors[].[name,trustAnchorId]' --output text
aws rolesanywhere list-profiles --query 'profiles[].[name,profileId]' --output text
aws iam list-roles --query "Roles[?starts_with(RoleName,'APRS') || starts_with(RoleName,'Greengrass')].RoleName" --output text
aws iam list-instance-profiles --query "InstanceProfiles[?starts_with(InstanceProfileName,'APRS')].InstanceProfileName" --output text
aws ssm describe-instance-information --query 'InstanceInformationList[].[InstanceId,Name]' --output text
aws ssm describe-activations --query 'ActivationList[].[ActivationId,IamRole]' --output text
aws s3api list-buckets --query "Buckets[?starts_with(Name,'aprs-')].Name" --output text
aws logs describe-log-groups --log-group-name-prefix /aws/greengrass --query 'logGroups[].logGroupName' --output text
aws cloudtrail describe-trails --query 'trailList[].[Name,HomeRegion,IsOrganizationTrail]' --output text
for r in $(printf '%s\n' us-east-1 "$AWS_REGION" <identity-center-region> | sort -u); do
  echo "== $r"
  aws --region "$r" events list-rules --name-prefix iot-fleet-access- --query 'Rules[].Name' --output text
  aws --region "$r" sns list-topics --query "Topics[?ends_with(TopicArn,':iot-fleet-access-alerts')].TopicArn" --output text
done
```

Replace `<identity-center-region>` with the region IAM Identity Center is enabled in.

## Remove the fleet's AWS resources

Do this in the account that holds them: the old account in situation A, the fleet account in situation B. Power off the Pis and the old management station first, so nothing re-creates what you delete. Work through the parts in order: later ones fail while earlier ones still refer to them.

### 1. Greengrass

Cancel active deployments, then delete all deployments, core devices and the fleet's private component versions:

```bash
for d in $(aws greengrassv2 list-deployments --history-filter ALL --query 'deployments[?deploymentStatus==`ACTIVE`].deploymentId' --output text); do
  aws greengrassv2 cancel-deployment --deployment-id "$d"
done
for d in $(aws greengrassv2 list-deployments --history-filter ALL --query 'deployments[].deploymentId' --output text); do
  aws greengrassv2 delete-deployment --deployment-id "$d"
done
for t in $(aws greengrassv2 list-core-devices --query 'coreDevices[].coreDeviceThingName' --output text); do
  aws greengrassv2 delete-core-device --core-device-thing-name "$t"
done
for c in $(aws greengrassv2 list-components --scope PRIVATE --query 'components[].arn' --output text); do
  for v in $(aws greengrassv2 list-component-versions --arn "$c" --query 'componentVersions[].arn' --output text); do
    aws greengrassv2 delete-component --arn "$v"
  done
done
```

### 2. Tunnels and jobs

```bash
for t in $(aws iotsecuretunneling list-tunnels --query 'tunnelSummaries[?status==`OPEN`].tunnelId' --output text); do
  aws iotsecuretunneling close-tunnel --tunnel-id "$t" --delete
done
for j in $(aws iot list-jobs --query 'jobs[].jobId' --output text); do
  aws iot delete-job --job-id "$j" --force
done
```

Greengrass carries out each deployment as an IoT job; any left after part 1 are deleted here.

### 3. Things and certificates

Detach each thing's certificates and delete the thing. Then detach each certificate's policies, deactivate it and delete it. This also removes the old fleet provisioning claim certificate.

```bash
for t in $(aws iot list-things --query 'things[].thingName' --output text); do
  for p in $(aws iot list-thing-principals --thing-name "$t" --query principals --output text); do
    aws iot detach-thing-principal --thing-name "$t" --principal "$p"
  done
  aws iot delete-thing --thing-name "$t"
done
for c in $(aws iot list-certificates --query 'certificates[].certificateArn' --output text); do
  for pol in $(aws iot list-attached-policies --target "$c" --query 'policies[].policyName' --output text); do
    aws iot detach-policy --policy-name "$pol" --target "$c"
  done
  aws iot update-certificate --certificate-id "${c##*/}" --new-status INACTIVE 2>/dev/null || true   # REVOKED stays REVOKED
  aws iot delete-certificate --certificate-id "${c##*/}"
done
```

Detaching takes effect asynchronously. If `delete-thing` or `delete-certificate` says something is still attached, wait a minute and run the loop again.

### 4. IoT policies, role alias, rings, provisioning template

A policy's non-default versions must be deleted before the policy itself:

```bash
for pol in IoTFleetCoreDevicePolicy GreengrassV2IoTThingPolicy GreengrassProvisioningClaimPolicy; do
  aws iot get-policy --policy-name "$pol" >/dev/null 2>&1 || continue
  for v in $(aws iot list-policy-versions --policy-name "$pol" --query 'policyVersions[?!isDefaultVersion].versionId' --output text); do
    aws iot delete-policy-version --policy-name "$pol" --policy-version-id "$v"
  done
  aws iot delete-policy --policy-name "$pol"
done
aws iot delete-role-alias --role-alias GreengrassV2TokenExchangeRoleAlias
for g in $(aws iot list-thing-groups --query 'thingGroups[].groupName' --output text); do
  case "$g" in *-Canary|*-Prod|APRS-Ring0|APRS-Ring1) aws iot delete-thing-group --thing-group-name "$g" ;; esac   # rings (old names too)
done
aws iot delete-provisioning-template --template-name IoTFleetTemplate     # old layout only
```

### 5. IAM Roles Anywhere

```bash
for p in $(aws rolesanywhere list-profiles --query "profiles[?name=='iot-fleet-station'].profileId" --output text); do
  aws rolesanywhere delete-profile --profile-id "$p"
done
for a in $(aws rolesanywhere list-trust-anchors --query "trustAnchors[?name=='iot-fleet-station'].trustAnchorId" --output text); do
  aws rolesanywhere delete-trust-anchor --trust-anchor-id "$a"
done
```

### 6. IAM roles and the instance profile

`IoTFleetStationRole` (step 8) and `GreengrassV2TokenExchangeRole` (step 5) exist today. `GreengrassFleetProvisioningRole` and `IoTFleetSSMServiceRole` come from the old layout. A role must lose its policies and instance profiles before it can be deleted. `GreengrassV2TokenExchangeRole` is AWS's suggested default name, so check that nothing else in the account uses it.

```bash
for r in IoTFleetStationRole GreengrassV2TokenExchangeRole GreengrassFleetProvisioningRole IoTFleetSSMServiceRole; do
  aws iam get-role --role-name "$r" >/dev/null 2>&1 || continue
  for p in $(aws iam list-role-policies --role-name "$r" --query PolicyNames --output text); do
    aws iam delete-role-policy --role-name "$r" --policy-name "$p"
  done
  for a in $(aws iam list-attached-role-policies --role-name "$r" --query 'AttachedPolicies[].PolicyArn' --output text); do
    aws iam detach-role-policy --role-name "$r" --policy-arn "$a"
  done
  for ip in $(aws iam list-instance-profiles-for-role --role-name "$r" --query 'InstanceProfiles[].InstanceProfileName' --output text); do
    aws iam remove-role-from-instance-profile --instance-profile-name "$ip" --role-name "$r"
  done
  aws iam delete-role --role-name "$r"
done
aws iam delete-instance-profile --instance-profile-name IoTFleetStationProfile 2>/dev/null || true
```

If the old management station ran on EC2, terminate that instance (or detach the profile from it) first.

### 7. Systems Manager hybrid nodes (old layout only)

The old layout registered each Pi as a hybrid managed node (`mi-…`). Deregister them and delete any activations:

```bash
for i in $(aws ssm describe-instance-information --query "InstanceInformationList[?starts_with(InstanceId,'mi-')].InstanceId" --output text); do
  aws ssm deregister-managed-instance --instance-id "$i"
done
for a in $(aws ssm describe-activations --query 'ActivationList[].ActivationId' --output text); do
  aws ssm delete-activation --activation-id "$a"
done
```

### 8. S3 buckets

The data and artifact buckets are versioned, so emptying them means deleting every object **version** and delete marker, not only the current objects. The easiest way is the S3 console: select the bucket, choose **Empty**, confirm, then **Delete**. From the CLI:

```bash
empty_bucket() {   # deletes every object version and delete marker, 1,000 at a time
  local b="$1" batch
  while batch="$(aws s3api list-object-versions --bucket "$b" --no-paginate --max-keys 1000 --output json | python3 -c '
import json, sys
d = json.load(sys.stdin)
objs = [{"Key": o["Key"], "VersionId": o["VersionId"]} for o in (d.get("Versions") or []) + (d.get("DeleteMarkers") or [])][:1000]
print(json.dumps({"Objects": objs, "Quiet": True}) if objs else "")')" && [ -n "$batch" ]; do
    aws s3api delete-objects --bucket "$b" --delete "$batch" >/dev/null
  done
}
for b in "iot-fleet-data-$ACCT" "iot-fleet-artifacts-$ACCT"; do
  aws s3api head-bucket --bucket "$b" 2>/dev/null || continue
  empty_bucket "$b" && aws s3api delete-bucket --bucket "$b"
done
```

### 9. CloudWatch log groups

The Pis' log forwarder created these:

```bash
for g in $(aws logs describe-log-groups --log-group-name-prefix /aws/greengrass --query 'logGroups[].logGroupName' --output text); do
  aws logs delete-log-group --log-group-name "$g"
done
```

### 10. Fleet-account trail and alerts (step 9)

Delete these only if step 9 created them: the inventory lists rules named `iot-fleet-access-*`, a topic `iot-fleet-access-alerts` and a trail `iot-fleet-account-trail`. Leave any other trail alone. In situation A, an earlier version of step 9 may also have created the `iot-fleet-access-identity-center` rule here.

```bash
for r in $(printf '%s\n' us-east-1 "$AWS_REGION" <identity-center-region> | sort -u); do
  for rule in $(aws --region "$r" events list-rules --name-prefix iot-fleet-access- --query 'Rules[].Name' --output text); do
    aws --region "$r" events remove-targets --rule "$rule" --ids email
    aws --region "$r" events delete-rule --name "$rule"
  done
  for t in $(aws --region "$r" sns list-topics --query "Topics[?ends_with(TopicArn,':iot-fleet-access-alerts')].TopicArn" --output text); do
    aws --region "$r" sns delete-topic --topic-arn "$t"
  done
done
aws cloudtrail delete-trail --name iot-fleet-account-trail 2>/dev/null || true
if aws s3api head-bucket --bucket "iot-fleet-cloudtrail-$ACCT" 2>/dev/null; then
  empty_bucket "iot-fleet-cloudtrail-$ACCT" && aws s3api delete-bucket --bucket "iot-fleet-cloudtrail-$ACCT"
fi
```

The SNS email subscriptions go with the topics. In situation B, the fleet's service control policy lets only an `AdministratorAccess` session make these deletions, so do them with a TEAM request (or before Part 4).

### 11. Check nothing is left

Run the [inventory](#take-an-inventory-first) again. Every command should print nothing (or `None`), apart from anything you deliberately kept.

## Prepare the old account as the management account

Situation A only. Once the fleet's resources are gone, the old account holds Identity Center and, usually, an Organization. In the IAM Identity Center console:

1. **Old permission sets.** If an earlier step 9 created `IoTFleetReadOnly` and `IoTFleetBreakGlass`, go to **AWS accounts**, select this account, and remove their assignments. Then delete both sets under **Permission sets**. `workstation/setup-org.sh` creates them again, on the fleet account.
2. **Keep or reset Identity Center.** Keeping it is simplest: users, MFA devices, groups and the access portal URL all stay. To reset it completely, delete the IAM Identity Center configuration (in its **Settings**). That deletes every user, group, permission set and assignment, and a new instance gets a new access portal URL. You then do the [step 2 prerequisites](FIRST-TIME-SETUP.md#step-2-workstation2_configure_credentialssh-then-workstation2_configure_credentialssh---org) from the start, signed in as root.
3. **`AdministratorAccess` on this account.** The old setup assigned it here, which TEAM can't work with (it can't manage a permission set provisioned to the management account). Don't remove it yet: create `IoTFleetOrgAdministrator`, assign it to `IoTFleetOrgAdmins` on this account (step 2 prerequisites, items 7 and 8), and sign in with it. Only then remove the `AdministratorAccess` assignment here. If you remove it first, only the root user can get back in.
4. **IAM users and access keys.** Check **IAM → Users** for users or access keys made along the way, and delete what isn't needed. The project uses none.

Then continue with the step 2 prerequisites: create the Organization if there isn't one, then the fleet and TEAM member accounts.

## Organization-level resources

Situation B, and only to remove these for good. Use the `fleet-org` profile (the management account, with `IoTFleetOrgAdministrator`). Re-running `workstation/setup-org.sh` repairs them, so you don't need to delete them before a normal reset.

| Resource | How to remove it |
|---|---|
| SCP `IoTFleetGuardrails` | **Organizations → Policies → Service control policies →** `IoTFleetGuardrails` → **Targets**: detach it from the fleet account, then delete it. The fleet account keeps AWS's `FullAWSAccess`: an account must always have at least one SCP. Leave SCPs enabled unless you use them nowhere else |
| Organization trail `iot-fleet-org-trail` | **CloudTrail → Trails** (in its home region) → delete. Then empty and delete the bucket `iot-fleet-org-cloudtrail-<management account>` (`empty_bucket` above works). Delete trails before closing any account: CloudTrail trails keep delivering after an account is closed |
| Alerts | in `us-east-1`, the Identity Center region and the fleet region: the `iot-fleet-access-*` EventBridge rules (remove the `email` target first) and the `iot-fleet-access-alerts` topic, as in [part 10](#10-fleet-account-trail-and-alerts-step-9) |
| Permission sets `IoTFleetReadOnly`, `IoTFleetBreakGlass` | **IAM Identity Center → AWS accounts →** the fleet account: remove their assignments. Then delete the sets |
| CloudTrail trusted access | only if nothing else uses it: **Organizations → Services → CloudTrail → Disable trusted access** |

**TEAM account.** Follow TEAM's [uninstall guide](https://aws-samples.github.io/iam-identity-center-team/docs/deployment/uninstall.html): it runs `deployment/destroy.sh`, removes the TEAM application from Identity Center, and leaves the versioned Amplify bucket for you to empty and delete. The guide says it leaves the delegated administrator configuration in place. Deregister the TEAM account yourself (Identity Center, CloudTrail Lake, account management) from the management account, and delete the CloudTrail Lake organization event data store in the TEAM account. An event data store bills for the data it keeps, and it has termination protection that must be turned off before you can delete it.

## Closing the fleet account instead

Closing the fleet account and creating a new one gives a perfectly clean account, but it has costs, so clean in place for routine resets:

- **Quota.** A closed member account still counts toward the Organization's account quota for its 90-day post-closure period. The default quota is 10 accounts, and new Organizations may get fewer. A few resets can use it up.
- **Email.** A closed account's root email address can't be used for another AWS account. Change it before closing if you want to reuse it.
- **Trails.** Delete the account's own CloudTrail trails first. They keep delivering after closure.
- **Removal from the Organization.** The account stays in the Organization, marked `CLOSED`, until it's permanently closed.

Details: [Closing a member account](https://docs.aws.amazon.com/organizations/latest/userguide/orgs_manage_accounts_close.html), [Close an AWS account](https://docs.aws.amazon.com/accounts/latest/reference/manage-acct-closing.html), [Organizations quotas](https://docs.aws.amazon.com/organizations/latest/userguide/orgs_reference_limits.html).

## Administrator workstation

**New VM:** nothing to clean. Follow [Part 1](FIRST-TIME-SETUP.md#part-1-administrator-workstation-setup).

**Reusing a VM:**

```bash
# AWS profiles and cached sign-ins
aws configure list-profiles                     # remove the fleet, fleet-org and fleet-old sections from ~/.aws/config
rm -rf ~/.aws/sso/cache ~/.aws/cli/cache
# local state in the checkout: env.sh, ca.pem, build/, ssh/, releases history, enrollments ...
git -C ~/source/aprs-fleet clean -ndX           # preview: lists only files .gitignore covers
git -C ~/source/aprs-fleet clean -fdX           # delete them
# old host keys: the management station and build Pi get new ones
ssh-keygen -R <management-station>
ssh-keygen -R <build-pi>
```

`git clean -X` removes only ignored files. Committed files, including the pins `workstation/image/base-images.lock` and `workstation/image/greengrass/artifacts.lock`, stay. Delete old image files (`edge-*.img.xz`, `edge-image-bundle-*.tar`) too: they contain the old management station's CA certificate and SSH key.

## Management station

**New VM:** follow [Part 3](FIRST-TIME-SETUP.md#part-3-management-station-setup). The installer creates new CAs, a new SSH key and new enrollment state.

**The old VM:** delete it and its disk. `/etc/iot-fleet/private` holds the old station CA and Roles Anywhere CA keys, and `/var/lib/iot-fleet` holds the SSH key that old Pi images accept. With the AWS side removed they open nothing in AWS, but there's no reason to keep them.

## Pis and SD cards

Every Pi must be reflashed with an image built from the **new** management station's bundle ([DEVICE-SETUP.md](DEVICE-SETUP.md)). Old images trust the old station CA and SSH key, and they'd fail to enroll with the new station. Old enrollment tokens are worthless: the new station has none of their hashes. After reflashing, write a new token to each card and enroll it again.

## Then

Start at [FIRST-TIME-SETUP.md](FIRST-TIME-SETUP.md): situation A from the step 2 prerequisites (Organization and member accounts), situation B from step 3. Afterwards, the [sandbox acceptance sequence](TESTING.md#sandbox-acceptance-sequence-two-pis) is a good first exercise of the new installation.
