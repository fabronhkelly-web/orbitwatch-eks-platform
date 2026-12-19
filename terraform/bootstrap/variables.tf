variable "region" {
  description = "AWS region for the state bucket and everything else."
  type        = string
  default     = "us-east-1"
}

variable "github_repository" {
  description = "GitHub repository in owner/name form."
  type        = string
  default     = "fabronhkelly-web/orbitwatch-eks-platform"

  validation {
    condition     = can(regex("^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$", var.github_repository))
    error_message = "Use the owner/name form, e.g. octocat/orbitwatch-eks-platform."
  }
}

variable "create_github_oidc_provider" {
  description = "Set to false if the account already has the token.actions.githubusercontent.com OIDC provider."
  type        = bool
  default     = true
}
