# ===================================================================================
# GitHub Actions: OIDC로 역할을 받아 배포 (액세스 키 없음)
# ===================================================================================
resource "aws_iam_openid_connect_provider" "github" {
  count           = var.create_github_oidc_provider ? 1 : 0
  url             = "https://token.actions.githubusercontent.com"
  client_id_list  = ["sts.amazonaws.com"]
  thumbprint_list = ["6938fd4d98bab03faadb97b34396831e3780aea1", "1c58a3a8518e8759bf075b76b750d4f2df264fcd"]
}

data "aws_iam_openid_connect_provider" "github" {
  count = var.create_github_oidc_provider ? 0 : 1
  url   = "https://token.actions.githubusercontent.com"
}

locals {
  github_oidc_arn = var.create_github_oidc_provider ? aws_iam_openid_connect_provider.github[0].arn : data.aws_iam_openid_connect_provider.github[0].arn

  github_oidc_sub_base = var.github_oidc_sub_prefix != "" ? var.github_oidc_sub_prefix : "repo:${var.github_repo}"
  # 역할을 받을 수 있는 sub 목록. 기본은 main 브랜치에서 돈 워크플로 하나(지금과 같음).
  # github_deploy_environment를 넣으면 그 GitHub Environment(필수 검토자 승인)를 거친 실행도 허용하고,
  # github_oidc_allow_main_ref=false로 main 직접 실행을 막으면 검토자 승인을 거친 배포만 역할을 받는다.
  github_oidc_subjects = compact([
    var.github_oidc_allow_main_ref ? "${local.github_oidc_sub_base}:ref:refs/heads/main" : "",
    var.github_deploy_environment != "" ? "${local.github_oidc_sub_base}:environment:${var.github_deploy_environment}" : "",
  ])
}

resource "aws_iam_role" "github_actions" {
  name = "${var.project}-github-actions"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = local.github_oidc_arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
          # 위 locals의 sub 목록 중 하나와 일치해야 역할을 받을 수 있음(기본: main 브랜치 워크플로)
          "token.actions.githubusercontent.com:sub" = local.github_oidc_subjects
        }
      }
    }]
  })
}

resource "aws_iam_role_policy" "github_actions" {
  name = "deploy"
  role = aws_iam_role.github_actions.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["ecr:GetAuthorizationToken"]
        Resource = "*"
      },
      {
        Effect = "Allow"
        Action = [
          "ecr:BatchCheckLayerAvailability", "ecr:InitiateLayerUpload", "ecr:UploadLayerPart",
          "ecr:CompleteLayerUpload", "ecr:PutImage", "ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer",
          "ecr:DescribeImages"
        ]
        Resource = [for r in aws_ecr_repository.this : r.arn]
      },
      {
        Effect   = "Allow"
        Action   = ["eks:DescribeCluster"]
        Resource = module.eks.cluster_arn
      }
    ]
  })
}

# ===================================================================================
# IRSA: 파드별 IAM 역할
# ===================================================================================
locals {
  oidc_provider = module.eks.oidc_provider # 예: oidc.eks.ap-northeast-2.amazonaws.com/id/XXXX
}

data "aws_iam_policy_document" "irsa_trust" {
  for_each = toset(concat(["api", "vault"], var.separate_db_accounts ? ["dbsetup"] : []))

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [module.eks.oidc_provider_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.oidc_provider}:sub"
      values   = ["system:serviceaccount:keeper:keeper-${each.key}"]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.oidc_provider}:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

# api: 비밀값 읽기만. KMS·S3 권한 없음 → 시연에서 KMS 호출 시 AccessDenied
resource "aws_iam_role" "api" {
  name               = "${var.project}-api"
  assume_role_policy = data.aws_iam_policy_document.irsa_trust["api"].json
}

resource "aws_iam_role_policy" "api" {
  name = "api"
  role = aws_iam_role.api.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["secretsmanager:GetSecretValue"]
      Resource = [local.db_secret_arn["api"], aws_secretsmanager_secret.app.arn]
    }]
  })
}

# vault: 서류 버킷 + KMS 복호화/데이터 키 생성 + 비밀값 읽기
resource "aws_iam_role" "vault" {
  name               = "${var.project}-vault"
  assume_role_policy = data.aws_iam_policy_document.irsa_trust["vault"].json
}

resource "aws_iam_role_policy" "vault" {
  name = "vault"
  role = aws_iam_role.vault.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
        Resource = "${aws_s3_bucket.docs.arn}/*"
      },
      {
        Effect   = "Allow"
        Action   = ["s3:ListBucket"]
        Resource = aws_s3_bucket.docs.arn
      },
      {
        Effect   = "Allow"
        Action   = ["kms:Decrypt", "kms:GenerateDataKey"]
        Resource = aws_kms_key.docs.arn
      },
      {
        Effect   = "Allow"
        Action   = ["secretsmanager:GetSecretValue"]
        Resource = [local.db_secret_arn["vault"], aws_secretsmanager_secret.app.arn]
      }
    ]
  })
}

# DB 설정 Job(배포 때 한 번): 마스터 비밀값으로 계정·테이블·권한을 만들고, 새 계정 비밀번호를 맞춘다.
# 마스터 비밀값을 읽는 것은 이 역할뿐이다(분리 후 api·vault는 마스터 비밀값을 읽지 못함).
resource "aws_iam_role" "dbsetup" {
  count              = var.separate_db_accounts ? 1 : 0
  name               = "${var.project}-dbsetup"
  assume_role_policy = data.aws_iam_policy_document.irsa_trust["dbsetup"].json
}

resource "aws_iam_role_policy" "dbsetup" {
  count = var.separate_db_accounts ? 1 : 0
  name  = "dbsetup"
  role  = aws_iam_role.dbsetup[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = ["secretsmanager:GetSecretValue"]
      Resource = [
        aws_db_instance.keeper.master_user_secret[0].secret_arn,
        aws_secretsmanager_secret.db_account["api"].arn,
        aws_secretsmanager_secret.db_account["vault"].arn,
      ]
    }]
  })
}
