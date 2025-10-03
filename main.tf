terraform {
  required_version = ">= 1.6"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.50"
    }
  }
}

provider "aws" {
  region = "us-east-1" # change to your preferred AWS region
}

# ---------- KMS (encryption) ----------
resource "aws_kms_key" "data" {
  description         = "KMS CMK for Poseidon subnetwork data"
  enable_key_rotation = true
}

resource "aws_kms_alias" "data" {
  name          = "alias/poseidon-data"
  target_key_id = aws_kms_key.data.key_id
}

# ---------- S3 Buckets ----------
locals {
  buckets = ["raw-ingest", "validated", "packs"]
}

resource "aws_s3_bucket" "b" {
  for_each            = toset(local.buckets)
  bucket              = "poseidon-${each.key}-${terraform.workspace}"
  force_destroy       = false
  object_lock_enabled = true
}

resource "aws_s3_bucket_ownership_controls" "own" {
  for_each = aws_s3_bucket.b
  bucket   = each.value.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_public_access_block" "block" {
  for_each                 = aws_s3_bucket.b
  bucket                   = each.value.id
  block_public_acls        = true
  block_public_policy      = true
  ignore_public_acls       = true
  restrict_public_buckets  = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "enc" {
  for_each = aws_s3_bucket.b
  bucket   = each.value.id
  rule {
    apply_server_side_encryption_by_default {
      kms_master_key_id = aws_kms_key.data.arn
      sse_algorithm     = "aws:kms"
    }
  }
}

resource "aws_s3_bucket_object_lock_configuration" "lock" {
  bucket = aws_s3_bucket.b["packs"].id
  rule {
    default_retention {
      mode = "COMPLIANCE"
      days = 90
    }
  }
}

# ---------- VPC ----------
resource "aws_vpc" "main" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_hostnames = true
}

resource "aws_subnet" "public" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = "10.0.1.0/24"
  map_public_ip_on_launch = true
}

resource "aws_internet_gateway" "igw" {
  vpc_id = aws_vpc.main.id
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.igw.id
  }
}

resource "aws_route_table_association" "public_assoc" {
  subnet_id      = aws_subnet.public.id
  route_table_id = aws_route_table.public.id
}

# ---------- Secrets (Story wallet) ----------
resource "aws_secretsmanager_secret" "story_wallet" {
  name = "poseidon/story-wallet"
}

resource "aws_secretsmanager_secret_version" "story_wallet_v" {
  secret_id     = aws_secretsmanager_secret.story_wallet.id
  secret_string = jsonencode({
    privateKey = "PASTE_YOUR_STORY_PRIVATE_KEY"
  })
}

# ---------- Queues ----------
resource "aws_sqs_queue" "validation" { name = "poseidon-validation" }
resource "aws_sqs_queue" "annotation" { name = "poseidon-annotation" }
resource "aws_sqs_queue" "packaging"  { name = "poseidon-packaging" }

# ---------- Enclave EC2 ----------
data "aws_ami" "enclave_ami" {
  most_recent = true
  owners      = ["amazon"]
  filter {
    name   = "name"
    values = ["al2023-ami-kernel-6.*-x86_64"]
  }
}

resource "aws_iam_role" "enclave_role" {
  name = "poseidon-enclave-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17",
    Statement = [{
      Action = "sts:AssumeRole",
      Effect = "Allow",
      Principal = { Service = "ec2.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy" "enclave_perms" {
  role = aws_iam_role.enclave_role.id
  policy = jsonencode({
    Version = "2012-10-17",
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject"]
        Resource = [
          aws_s3_bucket.b["raw-ingest"].arn   + "/*",
          aws_s3_bucket.b["validated"].arn    + "/*"
        ]
      },
      {
        Effect   = "Allow"
        Action   = ["kms:Decrypt", "kms:Encrypt", "kms:GenerateDataKey*"]
        Resource = aws_kms_key.data.arn
      },
      {
        Effect   = "Allow"
        Action   = ["secretsmanager:GetSecretValue"]
        Resource = aws_secretsmanager_secret.story_wallet.arn
      }
    ]
  })
}

resource "aws_iam_instance_profile" "enclave" {
  name = "poseidon-enclave-prof"
  role = aws_iam_role.enclave_role.name
}

resource "aws_instance" "enclave" {
  ami                  = data.aws_ami.enclave_ami.id
  instance_type        = "c7i.large"
  subnet_id            = aws_subnet.public.id
  iam_instance_profile = aws_iam_instance_profile.enclave.name
  enclave_options {
    enabled = true
  }

  user_data = <<'BASH'
#!/bin/bash
yum update -y
yum install -y nitro-cli jq
# TODO: Pull and run your anonymization container inside the enclave
BASH
}
