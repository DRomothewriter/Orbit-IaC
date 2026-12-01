# ==============================================================================
# ORBIT IAC - PRUEBAS DE INFRAESTRUCTURA (TERRAFORM TEST TDD)
# ==============================================================================
# Ejecuta aserciones automáticas en memoria mediante 'command = plan'
# sin necesidad de aprovisionar infraestructura real en AWS.

# Mock del proveedor AWS para pruebas unitarias sin dependencias externas
mock_provider "aws" {}

mock_provider "aws" {
  alias = "us-east-1"
}

# Mock de variables para el entorno de test
variables {
  environment  = "dev"
  project_name = "orbit"
  aws_region   = "us-east-2"
}

override_data {
  target = data.aws_vpc.default
  values = {
    id         = "vpc-0123456789abcdef0"
    cidr_block = "172.31.0.0/16"
  }
}

override_data {
  target = data.aws_subnets.default_public
  values = {
    ids = ["subnet-0123456789abcdef0"]
  }
}

override_data {
  target = data.aws_ami.ubuntu_24_04
  values = {
    id = "ami-0123456789abcdef0"
  }
}

override_data {
  target = data.aws_ami.ubuntu_24_04_arm64
  values = {
    id = "ami-0123456789abcdef1"
  }
}

override_data {
  target = data.aws_route53_zone.primary
  values = {
    zone_id = "Z0123456789ABCDEF"
    name    = "diego-romo-dev.com"
  }
}

override_resource {
  target = aws_acm_certificate.frontend_cert
  values = {
    arn         = "arn:aws:acm:us-east-1:123456789012:certificate/12345678-1234-1234-1234-123456789012"
    domain_name = "orbit.diego-romo-dev.com"
    domain_validation_options = [
      {
        domain_name           = "orbit.diego-romo-dev.com"
        resource_record_name  = "_a79865eb4cd1a6ab990a45779b4e0b96.orbit.diego-romo-dev.com."
        resource_record_type  = "CNAME"
        resource_record_value = "_x2.acm-validations.aws."
      }
    ]
  }
}





run "verify_security_group_rules" {
  command = plan

  assert {
    condition     = aws_security_group.backend_sg.name == "orbit-backend-sg-dev"
    error_message = "El nombre del Security Group no coincide con la convención de nomenclatura"
  }

  assert {
    condition     = length([for r in aws_security_group.backend_sg.ingress : r if r.from_port == 80 && r.to_port == 80]) == 1
    error_message = "El puerto HTTP 80 debe estar explícitamente configurado como regla de entrada"
  }

  assert {
    condition     = length([for r in aws_security_group.backend_sg.ingress : r if r.from_port == 443 && r.to_port == 443]) == 1
    error_message = "El puerto HTTPS 443 debe estar explícitamente configurado como regla de entrada"
  }

  assert {
    condition     = length([for r in aws_security_group.backend_sg.ingress : r if r.from_port == 10000 && r.to_port == 10100 && r.protocol == "udp"]) == 1
    error_message = "El rango UDP 10000-10100 para Mediasoup debe estar configurado como regla de entrada"
  }
}

run "verify_ec2_and_storage_defaults" {
  command = plan

  assert {
    condition     = aws_instance.backend.instance_type == "t3.small"
    error_message = "El tipo de instancia EC2 por defecto debe ser t3.small"
  }

  assert {
    condition     = aws_instance.backend.root_block_device[0].volume_size == 30
    error_message = "El tamaño por defecto del volumen raíz debe ser 30 GiB"
  }

  assert {
    condition     = aws_instance.backend.root_block_device[0].encrypted == true
    error_message = "El volumen raíz de la EC2 debe tener cifrado habilitado"
  }
}

run "verify_backend_resources" {
  command = plan

  assert {
    condition     = aws_s3_bucket.terraform_state.bucket == "orbit-terraform-state-us-east-2"
    error_message = "El nombre del bucket de estado de Terraform no coincide con el formato esperado"
  }

  assert {
    condition     = aws_dynamodb_table.terraform_locks.name == "orbit-terraform-locks"
    error_message = "El nombre de la tabla DynamoDB para locking no coincide con el formato esperado"
  }

  assert {
    condition     = aws_dynamodb_table.terraform_locks.hash_key == "LockID"
    error_message = "La partition key de la tabla DynamoDB debe ser obligatoriamente 'LockID'"
  }
}

run "verify_media_storage_bucket" {
  command = plan

  assert {
    condition     = aws_s3_bucket.media_storage.bucket == "orbit-media-storage-dev"
    error_message = "El bucket de almacenamiento multimedia debe nombrarse orbit-media-storage-dev"
  }

  assert {
    condition     = one(aws_s3_bucket_server_side_encryption_configuration.media_storage_encryption.rule).apply_server_side_encryption_by_default[0].sse_algorithm == "AES256"
    error_message = "El bucket de almacenamiento multimedia debe estar cifrado con algoritmo AES256"
  }

  assert {
    condition     = contains(one(aws_s3_bucket_cors_configuration.media_storage_cors.cors_rule).allowed_methods, "GET") && contains(one(aws_s3_bucket_cors_configuration.media_storage_cors.cors_rule).allowed_methods, "PUT") && contains(one(aws_s3_bucket_cors_configuration.media_storage_cors.cors_rule).allowed_methods, "POST")
    error_message = "Las reglas CORS deben permitir los métodos GET, PUT y POST"
  }
}


run "verify_backend_media_iam_permissions" {
  command = plan

  assert {
    condition     = aws_iam_policy.s3_media_access.name == "orbit-backend-s3-media-dev"
    error_message = "La política IAM de acceso a media debe llamarse orbit-backend-s3-media-dev"
  }
}

run "verify_frontend_storage_and_oac" {
  command = plan

  assert {
    condition     = aws_s3_bucket.frontend_static.bucket == "orbit-frontend-static-dev"
    error_message = "El bucket de frontend debe llamarse orbit-frontend-static-dev"
  }

  assert {
    condition     = aws_cloudfront_origin_access_control.frontend_oac.name == "orbit-frontend-oac-dev"
    error_message = "El OAC de CloudFront debe llamarse orbit-frontend-oac-dev"
  }
}

run "verify_cloudfront_distribution_and_spa_routing" {
  command = plan

  assert {
    condition     = aws_cloudfront_distribution.frontend.default_root_object == "index.html"
    error_message = "El default_root_object de CloudFront debe ser index.html"
  }

  assert {
    condition     = length([for e in aws_cloudfront_distribution.frontend.custom_error_response : e if e.error_code == 403 && e.response_code == 200 && e.response_page_path == "/index.html"]) == 1
    error_message = "CloudFront debe redirigir el error 403 a /index.html con código 200 para Angular SPA"
  }

  assert {
    condition     = length([for e in aws_cloudfront_distribution.frontend.custom_error_response : e if e.error_code == 404 && e.response_code == 200 && e.response_page_path == "/index.html"]) == 1
    error_message = "CloudFront debe redirigir el error 404 a /index.html con código 200 para Angular SPA"
  }
}

run "verify_dns_and_certificates" {
  command = plan

  assert {
    condition     = aws_acm_certificate.frontend_cert.domain_name == "orbit.diego-romo-dev.com"
    error_message = "El certificado ACM debe ser emitido para orbit.diego-romo-dev.com"
  }

  assert {
    condition     = aws_route53_record.frontend.name == "orbit.diego-romo-dev.com"
    error_message = "El registro DNS del frontend debe ser orbit.diego-romo-dev.com"
  }

  assert {
    condition     = aws_route53_record.backend_api.name == "api.orbit.diego-romo-dev.com"
    error_message = "El registro DNS del backend debe ser api.orbit.diego-romo-dev.com"
  }
}

run "verify_ecr_repository_and_lifecycle" {
  command = plan

  assert {
    condition     = aws_ecr_repository.backend.name == "orbit-backend"
    error_message = "El nombre del repositorio ECR debe ser orbit-backend"
  }

  assert {
    condition     = aws_ecr_repository.backend.image_scanning_configuration[0].scan_on_push == true
    error_message = "El escaneo de vulnerabilidades scan_on_push debe estar habilitado en ECR"
  }
}

run "verify_github_actions_oidc_role" {
  command = plan

  assert {
    condition     = aws_iam_openid_connect_provider.github_actions.url == "https://token.actions.githubusercontent.com"
    error_message = "La URL del proveedor OIDC debe ser https://token.actions.githubusercontent.com"
  }

  assert {
    condition     = aws_iam_role.github_actions.name == "orbit-github-actions-role-dev"
    error_message = "El rol IAM para GitHub Actions debe nombrarse orbit-github-actions-role-dev"
  }
}

run "verify_ec2_orchestration_setup" {
  command = plan

  assert {
    condition     = strcontains(aws_instance.backend.user_data, "/opt/orbit")
    error_message = "El script user_data debe configurar el directorio de orquestación /opt/orbit en la EC2"
  }

  assert {
    condition     = strcontains(aws_instance.backend.user_data, "docker-compose.prod.yml")
    error_message = "El script user_data debe preparar la configuración de docker-compose.prod.yml"
  }
}

run "verify_ec2_ecr_read_access" {
  command = plan

  assert {
    condition     = aws_iam_role_policy_attachment.ecr_read_only.policy_arn == "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly"
    error_message = "La instancia EC2 debe tener adjunta la política AmazonEC2ContainerRegistryReadOnly para poder hacer docker pull desde ECR"
  }
}

run "verify_observability_ec2_and_storage" {
  command = plan

  assert {
    condition     = aws_instance.observability.instance_type == "t4g.small"
    error_message = "La instancia de observabilidad debe usar t4g.small (ARM64) por defecto"
  }

  assert {
    condition     = aws_instance.observability.root_block_device[0].volume_size == 30
    error_message = "El volumen raíz de observabilidad debe ser de 30 GiB"
  }

  assert {
    condition     = aws_instance.observability.root_block_device[0].encrypted == true
    error_message = "El volumen raíz de observabilidad debe estar cifrado"
  }

  assert {
    condition     = aws_instance.observability.metadata_options[0].http_tokens == "required"
    error_message = "IMDSv2 (http_tokens = required) debe estar habilitado en la instancia de observabilidad"
  }

  assert {
    condition     = aws_instance.observability.metadata_options[0].http_put_response_hop_limit == 2
    error_message = "http_put_response_hop_limit debe ser 2 para permitir que contenedores Docker (lego/certbot) usen IMDSv2"
  }

  assert {
    condition     = aws_instance.observability.ebs_optimized == true
    error_message = "La instancia de observabilidad debe tener ebs_optimized habilitado"
  }

  assert {
    condition     = aws_instance.observability.monitoring == true
    error_message = "La instancia de observabilidad debe tener monitoreo detallado habilitado"
  }

  assert {
    condition     = strcontains(aws_instance.observability.user_data, "/opt/orbit-observability")
    error_message = "El script user_data debe configurar /opt/orbit-observability"
  }
}

run "verify_observability_security_group" {
  command = plan

  assert {
    condition     = aws_security_group.observability_sg.name == "orbit-observability-sg-dev"
    error_message = "El nombre del Security Group de observabilidad debe ser orbit-observability-sg-dev"
  }

  assert {
    condition     = length([for r in aws_security_group.observability_sg.ingress : r if r.from_port == 80 && r.to_port == 80]) == 0
    error_message = "El puerto HTTP 80 no debe exponerse al usar validación ACME DNS-01 con Route 53"
  }

  assert {
    condition     = length([for r in aws_security_group.observability_sg.ingress : r if r.from_port == 22 && r.to_port == 22]) == 0
    error_message = "El puerto SSH 22 no debe exponerse en observabilidad (administración vía AWS SSM)"
  }

  assert {
    condition     = length([for r in aws_security_group.observability_sg.ingress : r if r.from_port == 443 && r.to_port == 443]) == 1
    error_message = "El puerto HTTPS 443 debe estar habilitado para acceso a Grafana y webhooks"
  }

  assert {
    condition     = length([for r in aws_security_group.observability_sg.ingress : r if r.from_port == 10000]) == 0
    error_message = "La instancia de observabilidad no debe exponer puertos multimedia de Mediasoup"
  }
}

run "verify_observability_dns_and_iam" {
  command = plan

  assert {
    condition     = aws_route53_record.observability.name == "grafana.orbit.diego-romo-dev.com"
    error_message = "El registro DNS de Grafana debe ser grafana.orbit.diego-romo-dev.com"
  }

  assert {
    condition     = aws_iam_role.observability_ec2_role.name == "orbit-observability-ec2-role-dev"
    error_message = "El rol IAM de observabilidad debe llamarse orbit-observability-ec2-role-dev"
  }

  assert {
    condition     = aws_iam_policy.observability_bundle_read.name == "orbit-observability-bundle-read-dev"
    error_message = "La política IAM para leer bundles de observabilidad desde S3 debe llamarse orbit-observability-bundle-read-dev"
  }
}




