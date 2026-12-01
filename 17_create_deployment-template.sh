#!/bin/bash 
cd "$(dirname "$0")" || exit 1   # run from the repo root, wherever it lives
source ./env.sh

# WORKSTATION  (quoted 'EOF' keeps the ${...} placeholders for later)
cat > deployments/ring.json.tmpl <<'EOF'
{
  "targetArn": "arn:aws:iot:${AWS_REGION}:${ACCOUNT_ID}:thinggroup/${RING}",
  "deploymentName": "aprs-${RING}-${REL}",
  "components": {
    "aws.greengrass.Nucleus": {
      "componentVersion": "${NUCLEUS_VERSION}",
      "configurationUpdate": {"merge": "{\"interpolateComponentConfiguration\":true}"}
    },
    "aws.greengrass.TokenExchangeService": {"componentVersion": "${TES_VERSION}"},
    "aws.greengrass.LogManager": {
      "componentVersion": "${LOGMGR_VERSION}",
      "configurationUpdate": {"merge": "{\"logsUploaderConfiguration\":{\"systemLogsConfiguration\":{\"uploadToCloudWatch\":\"true\",\"minimumLogLevel\":\"INFO\"},\"componentLogsConfigurationMap\":{\"com.ne2z.aprs.Receiver\":{\"minimumLogLevel\":\"INFO\"},\"com.ne2z.aprs.Uploader\":{\"minimumLogLevel\":\"INFO\"}}},\"periodicUploadIntervalSec\":300}"}
    },
    "aws.greengrass.SystemsManagerAgent": {
      "componentVersion": "${SSMAGENT_VERSION}",
      "configurationUpdate": {"merge": "{\"SSMRegistrationRole\":\"${SSM_ROLE}\",\"SSMResourceTags\":[{\"Key\":\"fleet\",\"Value\":\"aprs\"},{\"Key\":\"ring\",\"Value\":\"${RING}\"}]}"}
    },
    "com.ne2z.aprs.Receiver": {
      "componentVersion": "${RX_VERSION}",
      "configurationUpdate": {"merge": "{\"MyCall\":\"${MYCALL}\",\"Gain\":\"42\",\"PPM\":\"0\"}"}
    },
    "com.ne2z.aprs.Uploader": {
      "componentVersion": "${UP_VERSION}",
      "configurationUpdate": {"merge": "{\"Bucket\":\"${DATA_BUCKET}\",\"IntervalSec\":\"300\"}"}
    }
  },
  "deploymentPolicies": {
    "failureHandlingPolicy": "ROLLBACK",
    "componentUpdatePolicy": {"timeoutInSeconds": 60, "action": "NOTIFY_COMPONENTS"},
    "configurationValidationPolicy": {"timeoutInSeconds": 60}
  },
  "iotJobConfiguration": {
    "jobExecutionsRolloutConfig": {
      "exponentialRate": {"baseRatePerMinute": 2, "incrementFactor": 2.0,
                          "rateIncreaseCriteria": {"numberOfSucceededThings": 2}},
      "maximumPerMinute": 20
    },
    "abortConfig": {"criteriaList": [
      {"failureType": "FAILED", "action": "CANCEL", "thresholdPercentage": 20, "minNumberOfExecutedThings": 2}
    ]},
    "timeoutConfig": {"inProgressTimeoutInMinutes": 30}
  }
}
EOF
