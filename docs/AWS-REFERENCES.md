# AWS references

Documentation for every AWS service and API this project uses, grouped by where it appears. Identity, credential and certificate management comes first because it carries the most risk. Verify links against current AWS documentation, since AWS reorganizes pages occasionally.

Steps are named as in [FIRST-TIME-SETUP.md](FIRST-TIME-SETUP.md#part-3-aws-resources-scripts): "Step 3.6" is the guide step that runs `workstation/5_create-token-exchange-role-n-alias.sh`. The table in Part 3 of the guide maps each script to its step.

## 1. Identity, credentials and certificates

### 1.1 Administrator access: IAM Identity Center (SSO)

Used by Steps 3.1 and 3.2 (`aws configure sso`, `aws sso login`). The administrator uses short-lived credentials, and no long-lived access keys exist. After the setup, standing administrator access is replaced by TEAM (section 1.1a).

- [What is IAM Identity Center](https://docs.aws.amazon.com/singlesignon/latest/userguide/what-is.html)
- [Getting started with IAM Identity Center (enable it)](https://docs.aws.amazon.com/singlesignon/latest/userguide/get-set-up-for-idc.html)
- [Organization and account instances of IAM Identity Center](https://docs.aws.amazon.com/singlesignon/latest/userguide/identity-center-instances.html)
- [Add users to the Identity Center directory](https://docs.aws.amazon.com/singlesignon/latest/userguide/addusers.html)
- [Permission sets](https://docs.aws.amazon.com/singlesignon/latest/userguide/permissionsetsconcept.html)
- [Set the session duration of a permission set](https://docs.aws.amazon.com/singlesignon/latest/userguide/howtosessionduration.html)
- [Assign user access to AWS accounts](https://docs.aws.amazon.com/singlesignon/latest/userguide/assignusers.html)
- [The AWS access portal URL (find and customize it)](https://docs.aws.amazon.com/singlesignon/latest/userguide/howtochangeURL.html)
- [Configuring the AWS CLI to use IAM Identity Center](https://docs.aws.amazon.com/cli/latest/userguide/cli-configure-sso.html)
- [`aws configure sso`](https://docs.aws.amazon.com/cli/latest/reference/configure/sso.html)
- [`aws sso login`](https://docs.aws.amazon.com/cli/latest/reference/sso/login.html)
- [Installing or updating AWS CLI v2](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html)
- [IAM security best practices (temporary credentials over long-term keys)](https://docs.aws.amazon.com/IAM/latest/UserGuide/best-practices.html)
- [`aws sts get-caller-identity`](https://docs.aws.amazon.com/cli/latest/reference/sts/get-caller-identity.html)

### 1.1a Accounts, people and guardrails (Part 2, Step 3.4 `workstation/setup-org.sh`, Step 3.10, Part 5)

Used to put the fleet in its own member account, guard it with a service control policy, replace standing administrator access with read-only and break-glass permission sets and approved TEAM requests, and alert on Identity Center and Organization changes, elevated sessions and root activity.

- [AWS Organizations: terminology and concepts (management and member accounts)](https://docs.aws.amazon.com/organizations/latest/userguide/orgs_getting-started_concepts.html)
- [Creating a member account in your organization](https://docs.aws.amazon.com/organizations/latest/userguide/orgs_manage_accounts_create.html)
- [Best practices for the management account](https://docs.aws.amazon.com/organizations/latest/userguide/orgs_best-practices_mgmt-acct.html)
- [Enabling and disabling policy types (SCPs)](https://docs.aws.amazon.com/organizations/latest/userguide/enable-policy-type.html)
- [SCP syntax](https://docs.aws.amazon.com/organizations/latest/userguide/orgs_manage_policies_scps_syntax.html)
- [Quotas for AWS Organizations (SCP size)](https://docs.aws.amazon.com/organizations/latest/userguide/orgs_reference_limits.html)
- [IAM condition key `aws:PrincipalArn`](https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_policies_condition-keys.html#condition-keys-principalarn)
- [IAM Identity Center delegated administration](https://docs.aws.amazon.com/singlesignon/latest/userguide/delegated-admin.html)
- [Creating a trail for an organization](https://docs.aws.amazon.com/awscloudtrail/latest/userguide/creating-trail-organization.html)
- [TEAM: prerequisites (including that it can't grant management-account access)](https://aws-samples.github.io/iam-identity-center-team/docs/deployment/prerequisites.html)
- [TEAM: deployment process](https://aws-samples.github.io/iam-identity-center-team/docs/deployment/deployment_process.html)
- [TEAM: administrator guide (eligibility and approver policies)](https://aws-samples.github.io/iam-identity-center-team/docs/guides/admin.html)

- [Root user best practices](https://docs.aws.amazon.com/IAM/latest/UserGuide/root-user-best-practices.html)
- [Multi-factor authentication in IAM Identity Center](https://docs.aws.amazon.com/singlesignon/latest/userguide/enable-mfa.html)
- [Add groups to the Identity Center directory](https://docs.aws.amazon.com/singlesignon/latest/userguide/addgroups.html)
- [Logging IAM Identity Center API calls with CloudTrail](https://docs.aws.amazon.com/singlesignon/latest/userguide/logging-using-cloudtrail.html)
- [Temporary elevated access management (TEAM) for IAM Identity Center](https://aws-samples.github.io/iam-identity-center-team/)
- [Service control policies (they don't apply to the management account)](https://docs.aws.amazon.com/organizations/latest/userguide/orgs_manage_policies_scps.html)
- [Creating a CloudTrail trail](https://docs.aws.amazon.com/awscloudtrail/latest/userguide/cloudtrail-create-and-update-a-trail.html)
- [Amazon S3 bucket policy for CloudTrail](https://docs.aws.amazon.com/awscloudtrail/latest/userguide/create-s3-bucket-policy-for-cloudtrail.html)
- [EventBridge: events from AWS services via CloudTrail](https://docs.aws.amazon.com/eventbridge/latest/userguide/eb-service-event-cloudtrail.html)
- [EventBridge event pattern operators (including wildcard)](https://docs.aws.amazon.com/eventbridge/latest/userguide/eb-create-pattern-operators.html)
- [EventBridge input transformation](https://docs.aws.amazon.com/eventbridge/latest/userguide/eb-transform-target-input.html)
- [Amazon SNS email notifications](https://docs.aws.amazon.com/sns/latest/dg/sns-email-notifications.html)

### 1.2 Management station credentials: EC2 instance profile

Used by Step 3.9 with `ec2` and `CRED_MODE=ec2`. The management station receives `IoTFleetStationRole` through the instance profile, and no access keys are created.

- [IAM roles for Amazon EC2](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/iam-roles-for-amazon-ec2.html)
- [Using instance profiles](https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_use_switch-role-ec2_instance-profiles.html)
- [IMDSv2 (instance metadata service, token-based)](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/configuring-instance-metadata-service.html)
- [`aws iam create-role`](https://docs.aws.amazon.com/cli/latest/reference/iam/create-role.html)
- [`aws iam put-role-policy`](https://docs.aws.amazon.com/cli/latest/reference/iam/put-role-policy.html)
- [`aws iam update-assume-role-policy`](https://docs.aws.amazon.com/cli/latest/reference/iam/update-assume-role-policy.html)
- [`aws iam get-role`](https://docs.aws.amazon.com/cli/latest/reference/iam/get-role.html)
- [IAM role trust policies](https://docs.aws.amazon.com/IAM/latest/UserGuide/roles-managingrole-editing-cli.html)
- [Least-privilege permissions](https://docs.aws.amazon.com/IAM/latest/UserGuide/best-practices.html#grant-least-privilege)
- [Policy evaluation logic](https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_policies_evaluation-logic.html)

### 1.3 Management station credentials: IAM Roles Anywhere (on-premises)

Used by Step 3.9 (run in Step 4.5) with `rolesanywhere <ca.pem>` and `CRED_MODE=rolesanywhere`. The management station's private CA signs a certificate that the management station exchanges for temporary role credentials. The CA certificate is the only item handed to the administrator, and it contains no secrets.

- [What is IAM Roles Anywhere](https://docs.aws.amazon.com/rolesanywhere/latest/userguide/introduction.html)
- [Getting started: trust anchor, profile, role](https://docs.aws.amazon.com/rolesanywhere/latest/userguide/getting-started.html)
- [Trust model (trust anchors and certificate requirements)](https://docs.aws.amazon.com/rolesanywhere/latest/userguide/trust-model.html)
- [Trust anchors](https://docs.aws.amazon.com/rolesanywhere/latest/userguide/trust-model.html#trust-anchor)
- [Profiles](https://docs.aws.amazon.com/rolesanywhere/latest/userguide/authentication-create-profile.html)
- [Obtaining temporary security credentials (`CreateSession`)](https://docs.aws.amazon.com/rolesanywhere/latest/userguide/authentication-sign-process.html)
- [Credential helper (`aws_signing_helper`)](https://docs.aws.amazon.com/rolesanywhere/latest/userguide/credential-helper.html)
- [Using `aws_signing_helper` as `credential_process` in the AWS CLI](https://docs.aws.amazon.com/rolesanywhere/latest/userguide/credential-helper.html#credential-helper-cli)
- [Role trust policy for Roles Anywhere](https://docs.aws.amazon.com/rolesanywhere/latest/userguide/trust-model.html#role-trust-policy)
- [Certificate revocation (CRLs) in Roles Anywhere](https://docs.aws.amazon.com/rolesanywhere/latest/userguide/revocation.html)
- [`aws rolesanywhere create-trust-anchor`](https://docs.aws.amazon.com/cli/latest/reference/rolesanywhere/create-trust-anchor.html)
- [`aws rolesanywhere create-profile`](https://docs.aws.amazon.com/cli/latest/reference/rolesanywhere/create-profile.html)
- [`aws rolesanywhere list-trust-anchors`](https://docs.aws.amazon.com/cli/latest/reference/rolesanywhere/list-trust-anchors.html)
- [`aws rolesanywhere list-profiles`](https://docs.aws.amazon.com/cli/latest/reference/rolesanywhere/list-profiles.html)
- [X.509 certificate basics (RFC 5280)](https://www.rfc-editor.org/rfc/rfc5280)

### 1.4 Device identity: AWS IoT X.509 certificates

Used by enrollment (`create-certificate-from-csr`), rotation and retirement. Each device generates its own key and sends a CSR. AWS IoT signs it, and the private key never leaves the device.

- [X.509 client certificates in AWS IoT](https://docs.aws.amazon.com/iot/latest/developerguide/x509-client-certs.html)
- [Device authentication and authorization](https://docs.aws.amazon.com/iot/latest/developerguide/device-authentication.html)
- [Create a client certificate from a CSR](https://docs.aws.amazon.com/iot/latest/developerguide/create-device-cert.html)
- [Use your own CA certificates (and certificate registration)](https://docs.aws.amazon.com/iot/latest/developerguide/manage-your-CA-certs.html)
- [Managing device certificates (activate, deactivate, revoke, rotate)](https://docs.aws.amazon.com/iot/latest/developerguide/manage-device-cert.html)
- [Server certificate and endpoint types (`describe-endpoint`)](https://docs.aws.amazon.com/iot/latest/developerguide/iot-endpoints.html)
- [Server authentication in AWS IoT Core (Amazon Trust Services CAs)](https://docs.aws.amazon.com/iot/latest/developerguide/server-authentication.html)
- [`aws iot create-certificate-from-csr`](https://docs.aws.amazon.com/cli/latest/reference/iot/create-certificate-from-csr.html)
- [`aws iot update-certificate`](https://docs.aws.amazon.com/cli/latest/reference/iot/update-certificate.html)
- [`aws iot describe-certificate`](https://docs.aws.amazon.com/cli/latest/reference/iot/describe-certificate.html)
- [`aws iot attach-thing-principal`](https://docs.aws.amazon.com/cli/latest/reference/iot/attach-thing-principal.html)
- [`aws iot detach-thing-principal`](https://docs.aws.amazon.com/cli/latest/reference/iot/detach-thing-principal.html)
- [`aws iot list-thing-principals`](https://docs.aws.amazon.com/cli/latest/reference/iot/list-thing-principals.html)
- [`aws iot list-principal-things`](https://docs.aws.amazon.com/cli/latest/reference/iot/list-principal-things.html)
- [`aws iot describe-endpoint`](https://docs.aws.amazon.com/cli/latest/reference/iot/describe-endpoint.html)

### 1.5 Device authorization: IoT policies and thing policy variables

Used by Step 3.7 (`IoTFleetCoreDevicePolicy`). The policy is bound to each device's own thing, so a device can act only as itself.

- [AWS IoT Core policies](https://docs.aws.amazon.com/iot/latest/developerguide/iot-policies.html)
- [AWS IoT Core policy variables (`iot:Connection.Thing.ThingName` and others)](https://docs.aws.amazon.com/iot/latest/developerguide/iot-policy-variables.html)
- [Thing policy variables](https://docs.aws.amazon.com/iot/latest/developerguide/thing-policy-variables.html)
- [Example AWS IoT policies](https://docs.aws.amazon.com/iot/latest/developerguide/example-iot-policies.html)
- [AWS IoT Core policy actions and resources](https://docs.aws.amazon.com/iot/latest/developerguide/iot-policy-actions.html)
- [Security best practices in AWS IoT Core](https://docs.aws.amazon.com/iot/latest/developerguide/security-best-practices.html)
- [`aws iot create-policy`](https://docs.aws.amazon.com/cli/latest/reference/iot/create-policy.html)
- [`aws iot create-policy-version`](https://docs.aws.amazon.com/cli/latest/reference/iot/create-policy-version.html)
- [`aws iot delete-policy-version`](https://docs.aws.amazon.com/cli/latest/reference/iot/delete-policy-version.html)
- [`aws iot list-policy-versions`](https://docs.aws.amazon.com/cli/latest/reference/iot/list-policy-versions.html)
- [`aws iot attach-policy`](https://docs.aws.amazon.com/cli/latest/reference/iot/attach-policy.html)
- [`aws iot detach-policy`](https://docs.aws.amazon.com/cli/latest/reference/iot/detach-policy.html)
- [`aws iot list-attached-policies`](https://docs.aws.amazon.com/cli/latest/reference/iot/list-attached-policies.html)
- [`aws iot get-policy`](https://docs.aws.amazon.com/cli/latest/reference/iot/get-policy.html)
- [`aws iot delete-policy`](https://docs.aws.amazon.com/cli/latest/reference/iot/delete-policy.html)

### 1.6 Device access to AWS services: token exchange role and role alias

Used by Step 3.6. A device presents its X.509 certificate to the IoT credentials provider and receives short-lived credentials. This is how it uploads to S3 under its own prefix.

- [Authorizing direct calls to AWS services using the IoT credentials provider](https://docs.aws.amazon.com/iot/latest/developerguide/authorizing-direct-aws.html)
- [Role alias (`CreateRoleAlias`)](https://docs.aws.amazon.com/iot/latest/developerguide/authorizing-direct-aws.html#create-role-alias)
- [AWS IoT credential provider: credentials endpoint](https://docs.aws.amazon.com/iot/latest/developerguide/authorizing-direct-aws.html#credentials-provider-endpoint)
- [Greengrass token exchange service and role](https://docs.aws.amazon.com/greengrass/v2/developerguide/device-service-role.html)
- [Using IoT thing attributes in credential-provider session tags](https://docs.aws.amazon.com/iot/latest/developerguide/authorizing-direct-aws.html#cred-provider-session-tags)
- [`aws iot create-role-alias`](https://docs.aws.amazon.com/cli/latest/reference/iot/create-role-alias.html)
- [`aws iot describe-role-alias`](https://docs.aws.amazon.com/cli/latest/reference/iot/describe-role-alias.html)
- [IAM `PassRole` permission](https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_use_passrole.html)
- [Confused deputy prevention (`aws:SourceArn`, `aws:SourceAccount`)](https://docs.aws.amazon.com/IAM/latest/UserGuide/confused-deputy.html)

### 1.7 Enrollment and secure remote access

Used by enrollment and `iotctl tunnel`. Tunnels replace inbound SSH on the devices, so no device exposes a listening port.

- [AWS IoT Secure Tunneling](https://docs.aws.amazon.com/iot/latest/developerguide/secure-tunneling.html)
- [How secure tunneling works](https://docs.aws.amazon.com/iot/latest/developerguide/secure-tunneling-concepts.html)
- [Secure tunneling security (tokens, TLS, IAM permissions)](https://docs.aws.amazon.com/iot/latest/developerguide/secure-tunneling-security.html)
- [Open a tunnel and use SSH](https://docs.aws.amazon.com/iot/latest/developerguide/secure-tunneling-tutorial.html)
- [Local proxy (`localproxy`)](https://docs.aws.amazon.com/iot/latest/developerguide/local-proxy.html)
- [`localproxy` source](https://github.com/aws-samples/aws-iot-securetunneling-localproxy)
- [`aws iotsecuretunneling open-tunnel`](https://docs.aws.amazon.com/cli/latest/reference/iotsecuretunneling/open-tunnel.html)
- [`aws iotsecuretunneling close-tunnel`](https://docs.aws.amazon.com/cli/latest/reference/iotsecuretunneling/close-tunnel.html)
- [`aws iotsecuretunneling list-tunnels`](https://docs.aws.amazon.com/cli/latest/reference/iotsecuretunneling/list-tunnels.html)
- [Provisioning devices that have device certificates (background on the options)](https://docs.aws.amazon.com/iot/latest/developerguide/provision-wo-cert.html)
- [Device provisioning overview](https://docs.aws.amazon.com/iot/latest/developerguide/iot-provision.html)

## 2. AWS IoT Core: things and groups (Steps 3.7 and 3.8, enrollment)

- [Managing things with the registry](https://docs.aws.amazon.com/iot/latest/developerguide/thing-registry.html)
- [Thing groups](https://docs.aws.amazon.com/iot/latest/developerguide/thing-groups.html)
- [Static thing groups](https://docs.aws.amazon.com/iot/latest/developerguide/thing-groups.html#static-thing-group)
- [`aws iot create-thing`](https://docs.aws.amazon.com/cli/latest/reference/iot/create-thing.html)
- [`aws iot describe-thing`](https://docs.aws.amazon.com/cli/latest/reference/iot/describe-thing.html)
- [`aws iot update-thing`](https://docs.aws.amazon.com/cli/latest/reference/iot/update-thing.html)
- [`aws iot delete-thing`](https://docs.aws.amazon.com/cli/latest/reference/iot/delete-thing.html)
- [`aws iot create-thing-group`](https://docs.aws.amazon.com/cli/latest/reference/iot/create-thing-group.html)
- [`aws iot describe-thing-group`](https://docs.aws.amazon.com/cli/latest/reference/iot/describe-thing-group.html)
- [`aws iot add-thing-to-thing-group`](https://docs.aws.amazon.com/cli/latest/reference/iot/add-thing-to-thing-group.html)
- [`aws iot remove-thing-from-thing-group`](https://docs.aws.amazon.com/cli/latest/reference/iot/remove-thing-from-thing-group.html)
- [`aws iot list-things-in-thing-group`](https://docs.aws.amazon.com/cli/latest/reference/iot/list-things-in-thing-group.html)
- [`aws iot list-thing-groups-for-thing`](https://docs.aws.amazon.com/cli/latest/reference/iot/list-thing-groups-for-thing.html)
- [MQTT topics and the device message broker](https://docs.aws.amazon.com/iot/latest/developerguide/topics.html)
- [MQTT over TLS on port 8883 and 443 (ALPN)](https://docs.aws.amazon.com/iot/latest/developerguide/protocols.html)
- [AWS IoT Core endpoints and quotas](https://docs.aws.amazon.com/general/latest/gr/iot-core.html)
- [AWS IoT Jobs](https://docs.aws.amazon.com/iot/latest/developerguide/iot-jobs.html) (`iotctl device`, `iotctl rotate`)
- [Jobs device MQTT API](https://docs.aws.amazon.com/iot/latest/developerguide/jobs-mqtt-api.html) (the device's `iot-jobs-agent`)
- [Job rollout, abort and timeout configuration](https://docs.aws.amazon.com/iot/latest/developerguide/jobs-configurations-details.html)
- [`aws iot create-job`](https://docs.aws.amazon.com/cli/latest/reference/iot/create-job.html), [`describe-job-execution`](https://docs.aws.amazon.com/cli/latest/reference/iot/describe-job-execution.html), [`cancel-job-execution`](https://docs.aws.amazon.com/cli/latest/reference/iot/cancel-job-execution.html)

## 3. AWS IoT Greengrass (Steps 3.6 and 3.8, releases, host updates)

- [What is AWS IoT Greengrass](https://docs.aws.amazon.com/greengrass/v2/developerguide/what-is-iot-greengrass.html)
- [Greengrass nucleus lite](https://docs.aws.amazon.com/greengrass/v2/developerguide/greengrass-nucleus-lite-component.html)
- [Install Greengrass nucleus lite](https://docs.aws.amazon.com/greengrass/v2/developerguide/install-greengrass-core-v2-lite.html)
- [Greengrass device authentication and authorization](https://docs.aws.amazon.com/greengrass/v2/developerguide/device-auth.html)
- [Greengrass device service role (token exchange)](https://docs.aws.amazon.com/greengrass/v2/developerguide/device-service-role.html)
- [Minimal IoT policy for Greengrass core devices](https://docs.aws.amazon.com/greengrass/v2/developerguide/device-auth.html#greengrass-core-minimal-iot-policy)
- [Develop Greengrass components](https://docs.aws.amazon.com/greengrass/v2/developerguide/develop-greengrass-components.html)
- [Component recipe reference](https://docs.aws.amazon.com/greengrass/v2/developerguide/component-recipe-reference.html)
- [Create deployments](https://docs.aws.amazon.com/greengrass/v2/developerguide/create-deployments.html)
- [Deployment configuration, rollout and timeout settings](https://docs.aws.amazon.com/greengrass/v2/developerguide/deployments-configuration.html)
- [`aws greengrassv2 create-deployment`](https://docs.aws.amazon.com/cli/latest/reference/greengrassv2/create-deployment.html)
- [`aws greengrassv2 list-deployments`](https://docs.aws.amazon.com/cli/latest/reference/greengrassv2/list-deployments.html)
- [`aws greengrassv2 list-effective-deployments`](https://docs.aws.amazon.com/cli/latest/reference/greengrassv2/list-effective-deployments.html)
- [`aws greengrassv2 get-core-device`](https://docs.aws.amazon.com/cli/latest/reference/greengrassv2/get-core-device.html)
- [`aws greengrassv2 list-installed-components`](https://docs.aws.amazon.com/cli/latest/reference/greengrassv2/list-installed-components.html)
- [`aws greengrassv2 describe-component`](https://docs.aws.amazon.com/cli/latest/reference/greengrassv2/describe-component.html)
- [`aws greengrassv2 create-component-version`](https://docs.aws.amazon.com/cli/latest/reference/greengrassv2/create-component-version.html)

- [Ubuntu snapshot service](https://snapshot.ubuntu.com/) (not AWS, and used only by the workstation: `workstation/hostupdate.sh` builds change sets from a snapshot; devices never contact it; see [Ubuntu's announcement](https://ubuntu.com/blog/ubuntu-snapshots-on-azure-ensuring-predictability-and-consistency-in-cloud-deployments))

## 4. Amazon S3 (Steps 3.5 and 3.6, release artifacts, data uploads)

The buckets block public access, use encryption, versioning and HTTPS-only policies, and deny device writes to the artifact bucket.

- [Security best practices for Amazon S3](https://docs.aws.amazon.com/AmazonS3/latest/userguide/security-best-practices.html)
- [Blocking public access](https://docs.aws.amazon.com/AmazonS3/latest/userguide/access-control-block-public-access.html)
- [Default encryption (SSE-S3)](https://docs.aws.amazon.com/AmazonS3/latest/userguide/default-bucket-encryption.html)
- [Versioning](https://docs.aws.amazon.com/AmazonS3/latest/userguide/Versioning.html)
- [Lifecycle configuration](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lifecycle-mgmt.html)
- [Bucket policies and requiring HTTPS (`aws:SecureTransport`)](https://docs.aws.amazon.com/AmazonS3/latest/userguide/example-bucket-policies.html#example-bucket-policies-HTTP-HTTPS)
- [Bucket policy examples](https://docs.aws.amazon.com/AmazonS3/latest/userguide/example-bucket-policies.html)
- [Policy resources and actions for S3](https://docs.aws.amazon.com/AmazonS3/latest/userguide/security_iam_service-with-iam.html)
- [`aws s3api create-bucket`](https://docs.aws.amazon.com/cli/latest/reference/s3api/create-bucket.html)
- [`aws s3api put-public-access-block`](https://docs.aws.amazon.com/cli/latest/reference/s3api/put-public-access-block.html)
- [`aws s3api get-public-access-block`](https://docs.aws.amazon.com/cli/latest/reference/s3api/get-public-access-block.html)
- [`aws s3api put-bucket-encryption`](https://docs.aws.amazon.com/cli/latest/reference/s3api/put-bucket-encryption.html)
- [`aws s3api get-bucket-encryption`](https://docs.aws.amazon.com/cli/latest/reference/s3api/get-bucket-encryption.html)
- [`aws s3api put-bucket-versioning`](https://docs.aws.amazon.com/cli/latest/reference/s3api/put-bucket-versioning.html)
- [`aws s3api get-bucket-versioning`](https://docs.aws.amazon.com/cli/latest/reference/s3api/get-bucket-versioning.html)
- [`aws s3api put-bucket-policy`](https://docs.aws.amazon.com/cli/latest/reference/s3api/put-bucket-policy.html)
- [`aws s3api get-bucket-policy`](https://docs.aws.amazon.com/cli/latest/reference/s3api/get-bucket-policy.html)
- [`aws s3api put-bucket-lifecycle-configuration`](https://docs.aws.amazon.com/cli/latest/reference/s3api/put-bucket-lifecycle-configuration.html)
- [`aws s3api head-bucket`](https://docs.aws.amazon.com/cli/latest/reference/s3api/head-bucket.html)
- [`aws s3api put-object`](https://docs.aws.amazon.com/cli/latest/reference/s3api/put-object.html)
- [`aws s3api list-objects-v2`](https://docs.aws.amazon.com/cli/latest/reference/s3api/list-objects-v2.html)
- [`aws s3 cp`](https://docs.aws.amazon.com/cli/latest/reference/s3/cp.html)
- [`aws s3 ls`](https://docs.aws.amazon.com/cli/latest/reference/s3/ls.html)

## 5. Amazon CloudWatch Logs (status and diagnostics)

- [What is CloudWatch Logs](https://docs.aws.amazon.com/AmazonCloudWatch/latest/logs/WhatIsCloudWatchLogs.html)
- [Greengrass logs and CloudWatch](https://docs.aws.amazon.com/greengrass/v2/developerguide/monitor-logs.html)
- [`aws logs describe-log-groups`](https://docs.aws.amazon.com/cli/latest/reference/logs/describe-log-groups.html)
- [`aws logs filter-log-events`](https://docs.aws.amazon.com/cli/latest/reference/logs/filter-log-events.html)

## 6. General AWS CLI and IAM background

- [AWS CLI v2 user guide](https://docs.aws.amazon.com/cli/latest/userguide/cli-chap-welcome.html)
- [AWS CLI configuration and credential precedence](https://docs.aws.amazon.com/cli/latest/userguide/cli-chap-authentication.html)
- [AWS CLI configuration files and named profiles](https://docs.aws.amazon.com/cli/latest/userguide/cli-configure-files.html)
- [IAM User Guide](https://docs.aws.amazon.com/IAM/latest/UserGuide/introduction.html)
- [IAM policy reference (JSON elements)](https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_policies.html)
- [IAM Access Analyzer policy validation](https://docs.aws.amazon.com/IAM/latest/UserGuide/access-analyzer-policy-validation.html)
- [Service Authorization Reference (actions, resources, condition keys per service)](https://docs.aws.amazon.com/service-authorization/latest/reference/reference.html)
- [Amazon EC2 security groups (management station network rules)](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/ec2-security-groups.html)
- [AWS CloudTrail (audit of API calls)](https://docs.aws.amazon.com/awscloudtrail/latest/userguide/cloudtrail-user-guide.html)
