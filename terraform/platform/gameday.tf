###############################################################################
# Game day 2 (docs/gameday): AWS Fault Injection Service sends one app node a real Spot
# interruption warning. Nothing runs until scripts/p5.sh gd2 starts the experiment, and an
# idle template costs nothing. A run costs about 20 cents ($0.10 per action-minute).
###############################################################################

locals {
  spot_nodes_tag = { key = "karpenter.sh/nodepool", value = "apps" } # k8s/karpenter/nodepool.yaml
}

data "aws_iam_policy_document" "fis_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["fis.amazonaws.com"]
    }
    # Only experiments in this account may use the role (confused deputy)
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:aws:fis:${var.region}:${data.aws_caller_identity.current.account_id}:experiment/*"]
    }
  }
}

data "aws_iam_policy_document" "fis_spot" {
  statement {
    sid       = "InterruptTheAppsSpotNodesOnly"
    actions   = ["ec2:SendSpotInstanceInterruptions"]
    resources = ["arn:aws:ec2:${var.region}:${data.aws_caller_identity.current.account_id}:instance/*"]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/${local.spot_nodes_tag.key}"
      values   = [local.spot_nodes_tag.value]
    }
  }
  statement {
    sid       = "FindThem" # has no resource-level permissions
    actions   = ["ec2:DescribeInstances"]
    resources = ["*"]
  }
}

resource "aws_iam_role" "fis" {
  name               = "${var.name}-fis-spot"
  assume_role_policy = data.aws_iam_policy_document.fis_trust.json
}

resource "aws_iam_role_policy" "fis" {
  name   = "spot-interruption"
  role   = aws_iam_role.fis.id
  policy = data.aws_iam_policy_document.fis_spot.json
}

resource "aws_fis_experiment_template" "spot_interruption" {
  description = "${var.name} game day 2: interrupt one Spot node of the app"
  role_arn    = aws_iam_role.fis.arn

  # FIS has no time limit of its own for this action. It ends when the instance is interrupted,
  # and p5.sh gd2 stops the experiment after 10 minutes whatever happens.
  stop_condition {
    source = "none"
  }

  action {
    name      = "interrupt-one-spot-node"
    action_id = "aws:ec2:send-spot-instance-interruptions"
    parameter {
      key   = "durationBeforeInterruption"
      value = "PT2M" # the warning real Spot interruptions give
    }
    target {
      key   = "SpotInstances"
      value = "one-app-node"
    }
  }

  target {
    name           = "one-app-node"
    resource_type  = "aws:ec2:spot-instance"
    selection_mode = "COUNT(1)" # never more than one
    resource_tag {
      key   = local.spot_nodes_tag.key
      value = local.spot_nodes_tag.value
    }
    filter {
      path   = "State.Name"
      values = ["running"]
    }
  }

  tags = { Name = "${var.name}-gd2-spot-interruption" }

  depends_on = [aws_iam_role_policy.fis]
}
