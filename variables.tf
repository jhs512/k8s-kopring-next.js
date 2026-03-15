variable "region" {
  description = "region"
  default     = "ap-northeast-2"
}

variable "prefix" {
  description = "Prefix for all resources"
  default     = "terra-2026-03"
}

variable "app_1_domain" {
  description = "app_1 domain"
  default     = "api.terraslog.oa.gg"
}

variable "infra_node" {
  description = "인프라 서비스(NPMplus, PG, Redis) 배치 노드 (ec2-001 또는 ec2-002)"
  default     = "ec2-001"
}
