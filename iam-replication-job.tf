##
# (c) 2021-2026
#     Cloud Ops Works LLC - https://cloudops.works/
#     Find us on:
#       GitHub: https://github.com/cloudopsworks
#       WebSite: https://cloudops.works
#     Distributed Under Apache v2.0 License
#

locals {
  # Attributes are read straight from var.bucket_config for the same reason as in iam.tf
  replication_job_enabled        = tobool(coalesce(try(var.bucket_config.replication.batch_job.create_role, null), false))
  replication_job_report_bucket  = try(coalesce(var.bucket_config.replication.batch_job.report_bucket), null)
  replication_job_report_prefix  = try(coalesce(var.bucket_config.replication.batch_job.report_prefix), "batch-replication-report")
  replication_job_report_kms_arn = try(coalesce(var.bucket_config.replication.batch_job.report_kms_key_arn), null)
  replication_job_statuses = coalescelist(
    [for status in flatten([try(var.bucket_config.replication.batch_job.object_statuses, [])]) : status if status != null && status != ""],
    ["NONE", "FAILED"]
  )
  # IAM role names are limited to 64 characters; long bucket names are shortened and kept unique with a hash.
  replication_job_role_default_name = length(local.bucket_name) <= 46 ? "${local.bucket_name}-batch-replication" : "${substr(local.bucket_name, 0, 37)}-${substr(md5(local.bucket_name), 0, 8)}-batch-replication"
  replication_job_role_name         = try(coalesce(var.bucket_config.replication.batch_job.role_name), local.replication_job_role_default_name)
  # The AWS provider has no resource for S3 Batch Operations jobs, so the job is exposed as an AWS CLI command.
  replication_job_command = local.replication_job_enabled ? join(" \\\n  ", [
    "aws s3control create-job",
    "--region ${data.aws_region.current.region}",
    "--account-id ${data.aws_caller_identity.current.account_id}",
    "--role-arn ${aws_iam_role.replication_job[0].arn}",
    "--priority 1",
    "--operation '${jsonencode({ S3ReplicateObject = {} })}'",
    "--manifest-generator '${jsonencode({
      S3JobManifestGenerator = {
        ExpectedBucketOwner  = data.aws_caller_identity.current.account_id
        SourceBucket         = module.this.s3_bucket_arn
        EnableManifestOutput = false
        Filter = {
          EligibleForReplication    = true
          ObjectReplicationStatuses = local.replication_job_statuses
        }
      }
    })}'",
    "--report '${local.replication_job_report_bucket == null ? jsonencode({ Enabled = false }) : jsonencode({
      Enabled                                                                       = true
      Bucket                                                                        = local.replication_job_report_bucket
      Prefix                                                                        = local.replication_job_report_prefix
      Format                                                                        = "Report_CSV_20180820"
      ReportScope                                                                   = "AllTasks"
    })}'",
    "--no-confirmation-required",
  ]) : null
}

data "aws_partition" "replication_job" {
  count = local.replication_job_enabled ? 1 : 0
}

data "aws_iam_policy_document" "replication_job_assume_role" {
  count = local.replication_job_enabled ? 1 : 0

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["batchoperations.s3.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "replication_job" {
  count = local.replication_job_enabled ? 1 : 0

  statement {
    sid       = "InitiateReplication"
    effect    = "Allow"
    actions   = ["s3:InitiateReplication"]
    resources = ["${module.this.s3_bucket_arn}/*"]
  }

  statement {
    sid    = "GenerateManifest"
    effect = "Allow"
    actions = [
      "s3:GetReplicationConfiguration",
      "s3:PutInventoryConfiguration",
    ]
    resources = [module.this.s3_bucket_arn]
  }

  dynamic "statement" {
    for_each = local.replication_job_report_bucket != null ? [local.replication_job_report_bucket] : []
    content {
      sid       = "WriteReport"
      effect    = "Allow"
      actions   = ["s3:PutObject"]
      resources = ["${statement.value}/${local.replication_job_report_prefix}/*"]
    }
  }

  dynamic "statement" {
    for_each = local.replication_job_report_kms_arn != null ? [local.replication_job_report_kms_arn] : []
    content {
      sid    = "EncryptReport"
      effect = "Allow"
      actions = [
        "kms:GenerateDataKey",
        "kms:Decrypt",
      ]
      resources = [statement.value]
      condition {
        test     = "StringLike"
        variable = "kms:ViaService"
        values   = ["s3.${try(split(":", statement.value)[3], "")}.${data.aws_partition.replication_job[0].dns_suffix}"]
      }
    }
  }
}

resource "aws_iam_role" "replication_job" {
  count              = local.replication_job_enabled ? 1 : 0
  name               = local.replication_job_role_name
  description        = "S3 Batch Replication jobs for bucket ${local.bucket_name}"
  assume_role_policy = data.aws_iam_policy_document.replication_job_assume_role[0].json
  tags               = local.all_tags

  lifecycle {
    precondition {
      condition     = try(tobool(local.versioning.enabled), false) == true
      error_message = "bucket_config.replication.batch_job.create_role requires bucket_config.versioning to be true: S3 only replicates from versioned buckets."
    }
    precondition {
      condition = try(coalesce(var.bucket_config.replication.role), null) != null && length(flatten([
        try(var.bucket_config.replication.rules, var.bucket_config.replication.rule, [])
      ])) > 0
      error_message = "bucket_config.replication.batch_job.create_role requires bucket_config.replication.role and rules: a job replicates existing objects through those rules."
    }
    precondition {
      condition     = local.replication_job_report_bucket == null || can(regex("^arn:[^:]+:s3:::[A-Za-z0-9._-]+$", local.replication_job_report_bucket))
      error_message = "bucket_config.replication.batch_job.report_bucket must be a bucket ARN (arn:aws:s3:::bucket-name) without an object path or wildcards."
    }
    precondition {
      condition     = local.replication_job_report_bucket == null || try(!endswith(local.replication_job_report_bucket, ":::${local.bucket_name}"), true)
      error_message = "bucket_config.replication.batch_job.report_bucket must not be this bucket: the reports would be replicated too."
    }
    precondition {
      condition     = can(regex("^[A-Za-z0-9/._-]*[A-Za-z0-9._-]$", local.replication_job_report_prefix))
      error_message = "bucket_config.replication.batch_job.report_prefix may only contain letters, digits and / . _ - and must not end with a slash."
    }
    precondition {
      condition     = local.replication_job_report_kms_arn == null || (local.replication_job_report_bucket != null && can(regex(local.kms_key_arn_pattern, local.replication_job_report_kms_arn)))
      error_message = "bucket_config.replication.batch_job.report_kms_key_arn must be a KMS key ARN (arn:aws:kms:region:account:key/id) and requires report_bucket."
    }
    precondition {
      condition     = length(setsubtract(local.replication_job_statuses, ["NONE", "FAILED", "COMPLETED", "REPLICA"])) == 0
      error_message = "bucket_config.replication.batch_job.object_statuses accepts only NONE, FAILED, COMPLETED and REPLICA."
    }
  }
}

resource "aws_iam_role_policy" "replication_job" {
  count  = local.replication_job_enabled ? 1 : 0
  name   = "s3-batch-replication"
  role   = aws_iam_role.replication_job[0].id
  policy = data.aws_iam_policy_document.replication_job[0].json
}
