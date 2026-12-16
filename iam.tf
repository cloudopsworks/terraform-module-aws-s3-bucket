##
# (c) 2021-2026
#     Cloud Ops Works LLC - https://cloudops.works/
#     Find us on:
#       GitHub: https://github.com/cloudopsworks
#       WebSite: https://cloudops.works
#     Distributed Under Apache v2.0 License
#

locals {
  # Each attribute is read straight from var.bucket_config: going through an intermediate local would make
  # create_role, and the resource counts, unknown as soon as any sibling attribute is unknown at plan time.
  replication_role_enabled   = tobool(coalesce(try(var.bucket_config.replication_destination.create_role, null), false))
  replication_source_buckets = [for arn in flatten([try(var.bucket_config.replication_destination.source_buckets, [])]) : arn if arn != null && arn != ""]
  replication_source_kms_arns = [
    for arn in flatten([try(var.bucket_config.replication_destination.source_kms_key_arns, [])]) : arn if arn != null && arn != ""
  ]
  # Falls back to the bucket's default SSE-KMS key, null when the bucket does not use a customer managed key.
  replication_kms_key_arn = try(
    coalesce(
      try(var.bucket_config.replication_destination.kms_key_arn, null),
      try(flatten([var.bucket_config.server_side_encryption_configuration.rule])[0].apply_server_side_encryption_by_default.kms_master_key_id, null)
    ),
    null
  )
  # IAM role names are limited to 64 characters; long bucket names are shortened and kept unique with a hash.
  replication_role_default_name = length(local.bucket_name) <= 52 ? "${local.bucket_name}-replication" : "${substr(local.bucket_name, 0, 43)}-${substr(md5(local.bucket_name), 0, 8)}-replication"
  replication_role_name         = try(coalesce(var.bucket_config.replication_destination.role_name), local.replication_role_default_name)
  kms_key_arn_pattern           = "^arn:[^:]+:kms:[^:]+:[0-9]{12}:key/[^*?]+$"
}

data "aws_partition" "current" {
  count = local.replication_role_enabled ? 1 : 0
}

data "aws_iam_policy_document" "replication_assume_role" {
  count = local.replication_role_enabled ? 1 : 0

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["s3.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "replication" {
  count = local.replication_role_enabled ? 1 : 0

  statement {
    sid    = "SourceBucketRead"
    effect = "Allow"
    actions = [
      "s3:GetReplicationConfiguration",
      "s3:ListBucket",
    ]
    resources = local.replication_source_buckets
  }

  statement {
    sid    = "SourceObjectRead"
    effect = "Allow"
    actions = [
      "s3:GetObjectVersionForReplication",
      "s3:GetObjectVersionAcl",
      "s3:GetObjectVersionTagging",
      # Required when the source bucket has Object Lock enabled
      "s3:GetObjectRetention",
      "s3:GetObjectLegalHold",
    ]
    resources = [for arn in local.replication_source_buckets : "${arn}/*"]
  }

  statement {
    sid    = "DestinationReplicate"
    effect = "Allow"
    actions = [
      "s3:ReplicateObject",
      "s3:ReplicateDelete",
      "s3:ReplicateTags",
    ]
    resources = ["${module.this.s3_bucket_arn}/*"]
  }

  dynamic "statement" {
    for_each = length(local.replication_source_kms_arns) > 0 ? [1] : []
    content {
      sid       = "SourceKmsDecrypt"
      effect    = "Allow"
      actions   = ["kms:Decrypt"]
      resources = local.replication_source_kms_arns
      condition {
        test     = "StringLike"
        variable = "kms:ViaService"
        values   = distinct([for arn in local.replication_source_kms_arns : "s3.${try(split(":", arn)[3], "")}.${data.aws_partition.current[0].dns_suffix}"])
      }
      # The encryption context is the bucket ARN when S3 Bucket Keys are enabled, the object ARN otherwise
      condition {
        test     = "StringLike"
        variable = "kms:EncryptionContext:aws:s3:arn"
        values   = flatten([for arn in local.replication_source_buckets : [arn, "${arn}/*"]])
      }
    }
  }

  dynamic "statement" {
    for_each = local.replication_kms_key_arn != null ? [local.replication_kms_key_arn] : []
    content {
      sid    = "DestinationKmsEncrypt"
      effect = "Allow"
      actions = [
        "kms:Encrypt",
        "kms:GenerateDataKey",
        # Required to verify S3 Bucket Keys
        "kms:Decrypt",
      ]
      resources = [statement.value]
      condition {
        test     = "StringLike"
        variable = "kms:ViaService"
        values   = ["s3.${data.aws_region.current.region}.${data.aws_partition.current[0].dns_suffix}"]
      }
      condition {
        test     = "StringLike"
        variable = "kms:EncryptionContext:aws:s3:arn"
        values   = [module.this.s3_bucket_arn, "${module.this.s3_bucket_arn}/*"]
      }
    }
  }
}

resource "aws_iam_role" "replication" {
  count              = local.replication_role_enabled ? 1 : 0
  name               = local.replication_role_name
  description        = "S3 replication into bucket ${local.bucket_name}"
  assume_role_policy = data.aws_iam_policy_document.replication_assume_role[0].json
  tags               = local.all_tags

  lifecycle {
    precondition {
      condition     = try(tobool(local.versioning.enabled), false) == true
      error_message = "bucket_config.replication_destination.create_role requires bucket_config.versioning to be true: S3 only replicates into versioned buckets."
    }
    precondition {
      condition     = length(local.replication_source_buckets) > 0
      error_message = "bucket_config.replication_destination.source_buckets must list at least one source bucket ARN when create_role is true."
    }
    precondition {
      condition     = alltrue([for arn in local.replication_source_buckets : can(regex("^arn:[^:]+:s3:::[A-Za-z0-9._-]+$", arn))])
      error_message = "bucket_config.replication_destination.source_buckets must contain bucket ARNs (arn:aws:s3:::bucket-name) without object paths or wildcards."
    }
    precondition {
      condition     = alltrue([for arn in local.replication_source_buckets : !endswith(arn, ":::${local.bucket_name}")])
      error_message = "bucket_config.replication_destination.source_buckets must not include this bucket."
    }
    precondition {
      condition     = alltrue([for arn in local.replication_source_kms_arns : can(regex(local.kms_key_arn_pattern, arn))])
      error_message = "bucket_config.replication_destination.source_kms_key_arns must contain KMS key ARNs (arn:aws:kms:region:account:key/id), not key IDs or aliases."
    }
    precondition {
      condition     = local.replication_kms_key_arn == null || can(regex(local.kms_key_arn_pattern, local.replication_kms_key_arn))
      error_message = "The replication role needs the full KMS key ARN of this bucket. Set bucket_config.replication_destination.kms_key_arn when server_side_encryption_configuration uses a key ID or alias."
    }
    precondition {
      condition     = local.replication_kms_key_arn == null || try(split(":", local.replication_kms_key_arn)[3] == data.aws_region.current.region, true)
      error_message = "The KMS key that encrypts the replicas must be in the same region as this bucket."
    }
  }
}

resource "aws_iam_role_policy" "replication" {
  count  = local.replication_role_enabled ? 1 : 0
  name   = "s3-replication"
  role   = aws_iam_role.replication[0].id
  policy = data.aws_iam_policy_document.replication[0].json
}
