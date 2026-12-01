# Project folder layout
aprs-fleet/
├── env.sh               # variables (section 3.5)
├── iam/                 # IAM trust + permission policies
├── iot/                 # IoT policies, provisioning template
├── components/
│   ├── com.ne2z.aprs.Receiver/{recipe.yaml, run-receiver.sh}
│   └── com.ne2z.aprs.Uploader/{recipe.yaml, uploader.py}
├── deployments/         # deployment template
├── releases/            # one file per release, listing versions
└── device/              # bootstrap.sh, config.yaml.tmpl, fleet.env, claim-certs/ (never commit)

If you keep this folder in git, add device/claim-certs/ to .gitignore. Those files let a device join your fleet.