#! /usr/bin/env bash

cat <<EOF > policy.json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": "route53:GetChange",
      "Resource": "arn:aws:route53:::change/*"
    },
    {
      "Effect": "Allow",
      "Action": [
        "route53:ChangeResourceRecordSets",
        "route53:ListResourceRecordSets"
      ],
      "Resource": "arn:aws:route53:::hostedzone/${ROUTE53_ZONE_ID}"
    }
  ]
}
EOF

aws iam create-policy \
  --policy-name CertManagerRoute53Policy \
  --policy-document file://policy.json

ACCOUNT_ID=$(aws sts get-caller-identity --query "Account" --output text)

# Query the user name dynamically and pass it to the attach command
USER_NAME=$(aws sts get-caller-identity --query "Arn" --output text | cut -d'/' -f2)

aws iam attach-user-policy \
    --user-name "$USER_NAME" \
    --policy-arn arn:aws:iam::${ACCOUNT_ID}:policy/CertManagerRoute53Policy
