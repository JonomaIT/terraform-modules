mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = { account_id = "111111111111" }
  }
  mock_data "aws_region" {
    defaults = { region = "us-east-1" }
  }
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }
  mock_resource "aws_cloudfront_distribution" {
    defaults = { arn = "arn:aws:cloudfront::111111111111:distribution/TEST" }
  }
  mock_resource "aws_acm_certificate" {
    defaults = {
      arn = "arn:aws:acm:us-east-1:111111111111:certificate/own"
      domain_validation_options = [{
        domain_name           = "cliente.com.br"
        resource_record_name  = "_abc.cliente.com.br."
        resource_record_type  = "CNAME"
        resource_record_value = "_def.acm-validations.aws."
        }, {
        domain_name           = "example.com"
        resource_record_name  = "_ghi.example.com."
        resource_record_type  = "CNAME"
        resource_record_value = "_jkl.acm-validations.aws."
      }]
    }
  }
  mock_resource "aws_acm_certificate_validation" {
    defaults = { certificate_arn = "arn:aws:acm:us-east-1:111111111111:certificate/own" }
  }
}

mock_provider "cloudflare" {
  mock_data "cloudflare_zone" {
    defaults = { id = "zone-cliente" }
  }
}

variables {
  prefix      = "jonomait"
  name        = "web-app"
  environment = "production"
  zone        = "example.com"
  hosts       = ["app.example.com"]
}

run "private_bucket_read_only_through_cloudfront" {
  command = plan

  assert {
    condition     = aws_s3_bucket.site.bucket == "jonomait-prd-web-app-111111111111"
    error_message = "Bucket named <prefix>-<env>-<app>-<account>."
  }

  assert {
    condition     = aws_s3_bucket_public_access_block.site.restrict_public_buckets && aws_s3_bucket_public_access_block.site.block_public_policy
    error_message = "The bucket is never public: only CloudFront (OAC) reads it."
  }

  assert {
    condition = (
      toset(aws_cloudfront_distribution.site.default_cache_behavior[0].allowed_methods) == toset(["GET", "HEAD", "OPTIONS"]) &&
      aws_cloudfront_distribution.site.default_cache_behavior[0].viewer_protocol_policy == "redirect-to-https"
    )
    error_message = "A static site only reads, over HTTPS."
  }

  assert {
    condition     = length(aws_cloudfront_distribution.site.custom_error_response) == 0
    error_message = "Without spa, missing pages are real errors."
  }

  assert {
    condition = (
      toset(flatten([for s in data.aws_iam_policy_document.site.statement : s.actions])) == toset(["s3:GetObject", "s3:ListBucket"]) &&
      alltrue([for s in data.aws_iam_policy_document.site.statement : one(s.condition).variable == "AWS:SourceArn"])
    )
    error_message = "CloudFront reads objects and may check that a key exists (so a missing page is a 404, not a 403), only from this distribution."
  }
}

run "one_bucket_by_default" {
  command = plan

  assert {
    condition     = length(aws_s3_bucket.failover) == 0 && length(aws_cloudfront_distribution.site.origin_group) == 0 && aws_cloudfront_distribution.site.default_cache_behavior[0].target_origin_id == "s3"
    error_message = "Without failover_region: one bucket, one origin."
  }
}

run "failover_bucket_in_another_region" {
  command = plan

  variables {
    failover_region = "sa-east-1"
  }

  assert {
    condition     = aws_s3_bucket.failover[0].bucket == "jonomait-prd-web-app-111111111111-sa-east-1" && aws_s3_bucket.failover[0].region == "sa-east-1"
    error_message = "The replica is <prefix>-<env>-<app>-<account>-<region>, in that region."
  }

  assert {
    condition = (
      aws_cloudfront_distribution.site.default_cache_behavior[0].target_origin_id == "s3-group" &&
      toset([for m in one(aws_cloudfront_distribution.site.origin_group).member : m.origin_id]) == toset(["s3", "s3-failover"]) &&
      toset(one(one(aws_cloudfront_distribution.site.origin_group).failover_criteria).status_codes) == toset([500, 502, 503, 504])
    )
    error_message = "CloudFront reads the replica when the primary answers 5xx (not 403/404, the SPA's paths)."
  }

  assert {
    condition     = aws_s3_bucket_public_access_block.failover[0].restrict_public_buckets && aws_s3_bucket_versioning.failover[0].versioning_configuration[0].status == "Enabled"
    error_message = "The replica is as private (and versioned) as the primary."
  }

  assert {
    condition     = toset(flatten([for s in data.aws_iam_policy_document.failover[0].statement : s.actions])) == toset(["s3:GetObject", "s3:ListBucket"])
    error_message = "The replica answers a missing page with a 404 too."
  }
}

run "failover_in_the_same_region_is_refused" {
  command = plan

  variables {
    failover_region = "us-east-1"
  }

  expect_failures = [aws_s3_bucket.failover]
}

run "platform_names_get_their_own_certificate" {
  command = plan

  assert {
    condition = (
      aws_acm_certificate.site.domain_name == var.hosts[0] &&
      cloudflare_dns_record.validation[var.hosts[0]].proxied == false
    )
    error_message = "One-label names under the platform's zone get the site's own certificate too: no dependency on the lab's wildcard (alb-shared)."
  }
}

run "customer_domain_gets_its_own_certificate" {
  command = plan

  variables {
    hosts       = ["cliente.com.br"]
    extra_zones = ["cliente.com.br"]
  }

  assert {
    condition = (
      aws_acm_certificate.site.domain_name == "cliente.com.br" &&
      cloudflare_dns_record.validation["cliente.com.br"].proxied == false &&
      cloudflare_dns_record.validation["cliente.com.br"].zone_id == "zone-cliente"
    )
    error_message = "A name in an extra zone gets the site's own certificate, validated by a DNS-only record in that zone."
  }
}

run "name_outside_every_zone_is_refused" {
  command = plan

  variables {
    hosts       = ["cliente.com.br"]
    extra_zones = []
  }

  expect_failures = [aws_acm_certificate.site]
}

run "spa_returns_index_for_unknown_paths" {
  command = plan

  variables {
    spa = true
  }

  assert {
    condition     = length(aws_cloudfront_distribution.site.custom_error_response) == 2
    error_message = "A single-page app maps 403 and 404 to /index.html."
  }
}

run "not_found_page_keeps_the_404" {
  command = plan

  variables {
    not_found_page = "/404.html"
  }

  assert {
    condition = (
      one(aws_cloudfront_distribution.site.custom_error_response).error_code == 404 &&
      one(aws_cloudfront_distribution.site.custom_error_response).response_code == 404 &&
      one(aws_cloudfront_distribution.site.custom_error_response).response_page_path == "/404.html"
    )
    error_message = "A missing path shows the site's page, with status 404 (not 200)."
  }
}

run "not_found_page_with_spa_is_refused" {
  command = plan

  variables {
    spa            = true
    not_found_page = "/404.html"
  }

  expect_failures = [var.not_found_page]
}

run "not_found_page_with_an_api_is_refused" {
  command = plan

  variables {
    api            = { domain = "abc123.lambda-url.us-east-1.on.aws", function_name = "jonomait-prd-web-app-api" }
    not_found_page = "/404.html"
  }

  expect_failures = [var.not_found_page]
}

run "not_found_page_is_a_path_from_the_root" {
  command = plan

  variables {
    not_found_page = "404.html"
  }

  expect_failures = [var.not_found_page]
}

run "platform_apex_for_its_owner_gets_its_own_certificate" {
  command = plan

  variables {
    hosts       = ["example.com"]
    zone_owners = { "example.com" = "web-app" }
  }

  assert {
    condition     = aws_acm_certificate.site.domain_name == "example.com"
    error_message = "The apex's owner gets a certificate for the apex."
  }
}

run "platform_apex_without_owner_is_refused" {
  command = plan

  variables {
    hosts = ["example.com"]
  }

  expect_failures = [aws_acm_certificate.site]
}

run "customer_zone_of_another_app_is_refused" {
  command = plan

  variables {
    hosts       = ["cliente.com.br"]
    extra_zones = ["cliente.com.br"]
    zone_owners = { "cliente.com.br" = "web-cliente" }
  }

  expect_failures = [aws_acm_certificate.site]
}

run "api_on_the_same_host_behind_the_distribution" {
  command = plan

  variables {
    spa = true
    api = { domain = "abc123.lambda-url.us-east-1.on.aws", function_name = "jonomait-prd-web-app-api" }
  }

  assert {
    condition = (
      one([for b in aws_cloudfront_distribution.site.ordered_cache_behavior : b.target_origin_id if b.path_pattern == "/api/*"]) == "api" &&
      aws_cloudfront_origin_access_control.api[0].origin_access_control_origin_type == "lambda" &&
      aws_lambda_permission.url[0].function_url_auth_type == "AWS_IAM" &&
      aws_lambda_permission.invoke[0].invoked_via_function_url == true
    )
    error_message = "/api/* goes to the function URL, which only this distribution may sign and invoke."
  }

  assert {
    condition     = length(aws_cloudfront_distribution.site.custom_error_response) == 0 && length(aws_cloudfront_function.spa) == 1
    error_message = "With an API, the app's routes are rewritten by a function on the bucket's behavior, not by error pages that would hide the API's errors."
  }
}

run "no_api_nothing_changes" {
  command = plan

  variables {
    spa = true
  }

  assert {
    condition     = length(aws_cloudfront_distribution.site.ordered_cache_behavior) == 0 && length(aws_cloudfront_distribution.site.custom_error_response) == 2 && length(aws_cloudfront_function.spa) == 0
    error_message = "A site without an API keeps the error pages and has no API behavior."
  }
}
