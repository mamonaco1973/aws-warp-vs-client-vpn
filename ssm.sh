#!/bin/bash
# ==============================================================================
# ssm.sh - run a command on a lab instance with SSM Run Command
#
# Sourced by apply.sh and validate.sh. No instance has SSH, RDP from
# outside or a public IP, so this is how the scripts look inside.
#
#   ssm_run INSTANCE_ID DOCUMENT COMMAND [COMMAND ...]
#
# DOCUMENT is AWS-RunShellScript or AWS-RunPowerShellScript. Prints the
# command's standard output; returns non-zero if it did not succeed.
# ==============================================================================

ssm_run() {
  local id=$1 doc=$2 params cmd_id status=Pending
  shift 2
  params=$(jq -nc '{commands: $ARGS.positional, executionTimeout: ["600"]}' \
    --args "$@")
  cmd_id=$(aws ssm send-command --instance-ids "${id}" \
    --document-name "${doc}" --parameters "${params}" \
    --query Command.CommandId --output text) || return 1

  for _ in $(seq 1 130); do
    sleep 5
    status=$(aws ssm get-command-invocation --command-id "${cmd_id}" \
      --instance-id "${id}" --query Status --output text 2>/dev/null \
      || echo Pending)
    case "${status}" in
      Pending|InProgress|Delayed) continue ;;
      *) break ;;
    esac
  done

  aws ssm get-command-invocation --command-id "${cmd_id}" \
    --instance-id "${id}" --query StandardOutputContent --output text
  [[ "${status}" == "Success" ]]
}

# ssm_online INSTANCE_ID: the SSM agent has checked in.
ssm_online() {
  [[ "$(aws ssm describe-instance-information \
    --filters "Key=InstanceIds,Values=$1" \
    --query "InstanceInformationList[0].PingStatus" --output text \
    2>/dev/null)" == "Online" ]]
}
