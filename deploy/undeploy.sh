#!/usr/bin/env bash
# Take down what deploy/deploy.sh put up: delete the CloudFormation stack (the EC2
# instance running twin_app.py and the AIS consumer, its Elastic IP, CloudFront, the
# Lambdas, their schedules, roles and log groups, and /3d-port/twin-image).
#
#   AWS_PROFILE=... ./deploy/undeploy.sh
#
# Run it with the same account and region as deploy.sh. It asks before deleting
# anything unless YES=1. Kept unless asked for:
#   the ECR repository 3d-port-ais and its images   PURGE=1 deletes them
#   the secret 3d-port/aisstream-api-key              PURGE=1 deletes it (no recovery window)
#   the data in s3://$BUCKET (ais, tide, coastal_flooding): never deleted here
# Settings, all optional: STACK (ais-3d-port)  BUCKET (kieser-public)  PORT_REGION (us-east-1)
#
# The page on Vercel still forwards /api/* to the old CloudFront URL in
# scripts/twin_app/vercel.json: its API calls fail until the next deploy.
set -euo pipefail

STACK=${STACK:-ais-3d-port}
BUCKET=${BUCKET:-kieser-public}
PORT_REGION=${PORT_REGION:-us-east-1}
REPO=3d-port-ais
SECRET=3d-port/aisstream-api-key
PURGE=${PURGE:-}
export AWS_REGION=$PORT_REGION AWS_DEFAULT_REGION=$PORT_REGION

ACCOUNT=$(aws sts get-caller-identity --query Account --output text)

STACK_STATUS=$(aws cloudformation describe-stacks --stack-name "$STACK" \
  --query 'Stacks[0].StackStatus' --output text 2>/dev/null || echo NONE)
HAVE_REPO=$(aws ecr describe-repositories --repository-names "$REPO" >/dev/null 2>&1 && echo 1 || true)
HAVE_SECRET=$(aws secretsmanager describe-secret --secret-id "$SECRET" >/dev/null 2>&1 && echo 1 || true)

echo "Undeploying from account $ACCOUNT ($PORT_REGION):"
if [[ $STACK_STATUS == NONE ]]; then
  echo "  stack $STACK: not found, nothing to delete"
else
  echo "  delete stack $STACK ($STACK_STATUS)"
fi
if [[ -n $HAVE_REPO ]]; then
  [[ -n $PURGE ]] && echo "  delete ECR repository $REPO and all its images" \
                  || echo "  keep ECR repository $REPO (PURGE=1 deletes it)"
fi
if [[ -n $HAVE_SECRET ]]; then
  [[ -n $PURGE ]] && echo "  delete secret $SECRET" \
                  || echo "  keep secret $SECRET (PURGE=1 deletes it)"
fi
echo "  keep the data in s3://$BUCKET"

if [[ $STACK_STATUS == NONE && ( -z $PURGE || ( -z $HAVE_REPO && -z $HAVE_SECRET ) ) ]]; then
  # A stack in another region (deployed with another PORT_REGION): say where it is
  for r in $(aws ec2 describe-regions --query 'Regions[].RegionName' --output text 2>/dev/null); do
    [[ $r == "$PORT_REGION" ]] && continue
    if aws cloudformation describe-stacks --stack-name "$STACK" --region "$r" >/dev/null 2>&1; then
      echo "Stack $STACK is in $r, not $PORT_REGION: run again with PORT_REGION=$r" >&2
      exit 1
    fi
  done
  echo "Nothing to do"
  exit 0
fi

if [[ ${YES:-} != 1 ]]; then
  read -r -p "Type the stack name ($STACK) to go ahead: " ANSWER
  if [[ $ANSWER != "$STACK" ]]; then
    echo "Stopped: nothing deleted" >&2
    exit 1
  fi
fi

if [[ $STACK_STATUS != NONE ]]; then
  # Deleting the CloudFront distribution means disabling it first, so this takes a
  # while (often 5 to 15 minutes)
  echo "Deleting stack $STACK"
  aws cloudformation delete-stack --stack-name "$STACK"
  if ! aws cloudformation wait stack-delete-complete --stack-name "$STACK"; then
    echo "Stack deletion didn't finish. Resources it couldn't delete:" >&2
    aws cloudformation describe-stack-events --stack-name "$STACK" \
      --query "StackEvents[?ResourceStatus=='DELETE_FAILED'].[LogicalResourceId,ResourceStatusReason]" \
      --output text >&2 || true
    exit 1
  fi
  echo "Deleted stack $STACK"
fi

# The ECS Fargate consumer that ran before the EC2 one: deploy.sh stopped it and the
# stack deleted its service; remove the cluster if it is still there and empty
if [[ $(aws ecs describe-clusters --clusters 3d-port --query 'clusters[0].status' \
          --output text 2>/dev/null || true) == ACTIVE ]]; then
  aws ecs delete-cluster --cluster 3d-port >/dev/null 2>&1 \
    && echo "Deleted the old ECS cluster 3d-port" \
    || echo "Kept the old ECS cluster 3d-port: it still has services or tasks" >&2
fi

if [[ -n $PURGE ]]; then
  if [[ -n $HAVE_REPO ]]; then
    aws ecr delete-repository --repository-name "$REPO" --force >/dev/null
    echo "Deleted ECR repository $REPO"
  fi
  if [[ -n $HAVE_SECRET ]]; then
    aws secretsmanager delete-secret --secret-id "$SECRET" --force-delete-without-recovery >/dev/null
    echo "Deleted secret $SECRET: the next deploy needs AISSTREAM_API_KEY again"
  fi
fi

echo "Undeployed. The data in s3://$BUCKET is untouched."
echo "scripts/twin_app/vercel.json still points /api/* at the deleted CloudFront URL."
