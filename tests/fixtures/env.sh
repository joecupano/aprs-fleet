# Synthetic test environment. 111122223333 is the AWS documentation example
# account; no real account, credential or endpoint appears in tests.
export AWS_PROFILE=fleet-test-does-not-exist
export AWS_REGION=us-east-1
export ACCOUNT_ID=111122223333
export DATA_BUCKET=iot-fleet-data-111122223333
export ART_BUCKET=iot-fleet-artifacts-111122223333
export TES_ROLE=GreengrassV2TokenExchangeRole
export TES_ALIAS=GreengrassV2TokenExchangeRoleAlias
export DEVICE_POLICY=IoTFleetCoreDevicePolicy
export IOT_DATA_EP=example0000000-ats.iot.us-east-1.amazonaws.com
export IOT_CRED_EP=example0000000.credentials.iot.us-east-1.amazonaws.com
