# Pattern consumed by static sites (runtime = "cloudfront"): a private S3 bucket served by
# CloudFront through Origin Access Control. The site's public names come from the app-dns pattern
# (ADR-010), pointing at this distribution; Cloudflare stays in front (WAF, DDoS, Access).
# Must run with a provider in us-east-1: CloudFront only uses ACM certificates from there.
# With failover_region, a replica of the bucket in that region backs the primary (failover.tf).
# The certificate is the site's own, for all its names (certificate.tf).

locals {
  env_short = { staging = "stg", production = "prd", "shared-services" = "shr" }[var.environment]
  full_name = "${var.prefix}-${local.env_short}-${var.name}"
}

data "aws_caller_identity" "current" {}

data "aws_cloudfront_cache_policy" "optimized" {
  name = "Managed-CachingOptimized"
}

data "aws_cloudfront_response_headers_policy" "security" {
  name = "Managed-SecurityHeadersPolicy"
}

# ------------------------------------------------------------------- bucket
# Account ID in the name: bucket names are global. Versioned, so a bad deploy can be rolled back;
# old versions expire after 30 days.
resource "aws_s3_bucket" "site" {
  bucket        = "${local.full_name}-${data.aws_caller_identity.current.account_id}"
  force_destroy = var.force_destroy
}

resource "aws_s3_bucket_ownership_controls" "site" {
  bucket = aws_s3_bucket.site.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_public_access_block" "site" {
  bucket = aws_s3_bucket.site.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "site" {
  bucket = aws_s3_bucket.site.id

  versioning_configuration {
    status = "Enabled"
  }
}

# SSE-S3: the files are public through the site anyway; a customer managed key adds cost, not
# protection.
#trivy:ignore:AVD-AWS-0132
resource "aws_s3_bucket_server_side_encryption_configuration" "site" {
  bucket = aws_s3_bucket.site.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "site" {
  bucket = aws_s3_bucket.site.id

  rule {
    id     = "expire-old-versions"
    status = "Enabled"

    filter {}

    noncurrent_version_expiration {
      noncurrent_days = 30
    }
  }
}

# Only this distribution reads the bucket (OAC + SourceArn); nothing else, not even public URLs.
data "aws_iam_policy_document" "site" {
  statement {
    sid       = "CloudFrontReadOnly"
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.site.arn}/*"]

    principals {
      type        = "Service"
      identifiers = ["cloudfront.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "AWS:SourceArn"
      values   = [aws_cloudfront_distribution.site.arn]
    }
  }

  # Without ListBucket, S3 answers a missing key with 403 AccessDenied, so a
  # mistyped URL shows an S3 XML error instead of a real 404. This does not
  # expose a listing: the cache policy forwards no query strings (no
  # ?list-type) and "/" maps to index.html (default_root_object).
  statement {
    sid       = "CloudFrontNotFoundIs404"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.site.arn]

    principals {
      type        = "Service"
      identifiers = ["cloudfront.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "AWS:SourceArn"
      values   = [aws_cloudfront_distribution.site.arn]
    }
  }
}

resource "aws_s3_bucket_policy" "site" {
  bucket = aws_s3_bucket.site.id
  policy = data.aws_iam_policy_document.site.json

  depends_on = [aws_s3_bucket_public_access_block.site]
}

# ------------------------------------------------------------- distribution
resource "aws_cloudfront_origin_access_control" "site" {
  name                              = local.full_name
  description                       = "S3 origin of ${var.name}"
  origin_access_control_origin_type = "s3"
  signing_behavior                  = "always"
  signing_protocol                  = "sigv4"
}

# No AWS WAF: Cloudflare (proxied) is the edge of every public name, with its WAF and DDoS
# protection. No access logs yet: they arrive with the log-archive pipeline.
#trivy:ignore:AVD-AWS-0011
#trivy:ignore:AVD-AWS-0010
resource "aws_cloudfront_distribution" "site" {
  enabled             = true
  is_ipv6_enabled     = true
  http_version        = "http2and3"
  default_root_object = "index.html"
  comment             = "${var.name} (${var.environment})"
  aliases             = var.hosts
  price_class         = var.price_class

  origin {
    domain_name              = aws_s3_bucket.site.bucket_regional_domain_name
    origin_id                = "s3"
    origin_access_control_id = aws_cloudfront_origin_access_control.site.id
  }

  dynamic "origin" {
    for_each = local.api ? [1] : []

    content {
      domain_name              = var.api.domain
      origin_id                = "api"
      origin_access_control_id = aws_cloudfront_origin_access_control.api[0].id

      custom_origin_config {
        http_port              = 80
        https_port             = 443
        origin_protocol_policy = "https-only"
        origin_ssl_protocols   = ["TLSv1.2"]
      }
    }
  }

  dynamic "origin" {
    for_each = local.failover ? [1] : []

    content {
      domain_name              = aws_s3_bucket.failover[0].bucket_regional_domain_name
      origin_id                = "s3-failover"
      origin_access_control_id = aws_cloudfront_origin_access_control.site.id
    }
  }

  # The replica answers when the primary bucket returns 5xx or does not answer at all. 403 and 404
  # are not failures: they are the single-page app's unknown paths.
  dynamic "origin_group" {
    for_each = local.failover ? [1] : []

    content {
      origin_id = "s3-group"

      failover_criteria {
        status_codes = [500, 502, 503, 504]
      }

      member {
        origin_id = "s3"
      }

      member {
        origin_id = "s3-failover"
      }
    }
  }

  # A static site only reads: no POST/PUT/DELETE reaches the bucket (an origin group only takes
  # GET, HEAD and OPTIONS anyway).
  default_cache_behavior {
    target_origin_id           = local.failover ? "s3-group" : "s3"
    allowed_methods            = ["GET", "HEAD", "OPTIONS"]
    cached_methods             = ["GET", "HEAD"]
    viewer_protocol_policy     = "redirect-to-https"
    compress                   = true
    cache_policy_id            = data.aws_cloudfront_cache_policy.optimized.id
    response_headers_policy_id = data.aws_cloudfront_response_headers_policy.security.id

    dynamic "function_association" {
      for_each = local.api && var.spa ? [1] : []

      content {
        event_type   = "viewer-request"
        function_arn = aws_cloudfront_function.spa[0].arn
      }
    }
  }

  dynamic "ordered_cache_behavior" {
    for_each = local.api ? [1] : []

    content {
      path_pattern             = "/api/*"
      target_origin_id         = "api"
      allowed_methods          = ["GET", "HEAD", "OPTIONS", "PUT", "POST", "PATCH", "DELETE"]
      cached_methods           = ["GET", "HEAD"]
      viewer_protocol_policy   = "https-only"
      compress                 = true
      cache_policy_id          = data.aws_cloudfront_cache_policy.disabled[0].id
      origin_request_policy_id = data.aws_cloudfront_origin_request_policy.all_viewer[0].id
    }
  }

  # Single-page apps without an API: unknown paths (403 from S3 with OAC) return index.html and the
  # app routes. With an API, the spa function does it on the bucket's behavior only (api.tf).
  dynamic "custom_error_response" {
    for_each = var.spa && !local.api ? [403, 404] : []

    content {
      error_code            = custom_error_response.value
      response_code         = 200
      response_page_path    = "/index.html"
      error_caching_min_ttl = 0
    }
  }

  # Other sites: the site's own page, still a 404. If the site has no such page, CloudFront answers
  # with the 404 it got looking for it.
  dynamic "custom_error_response" {
    for_each = var.not_found_page == null ? [] : [var.not_found_page]

    content {
      error_code            = 404
      response_code         = 404
      response_page_path    = custom_error_response.value
      error_caching_min_ttl = 10
    }
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    acm_certificate_arn      = local.certificate_arn
    ssl_support_method       = "sni-only"
    minimum_protocol_version = "TLSv1.2_2021"
  }
}
