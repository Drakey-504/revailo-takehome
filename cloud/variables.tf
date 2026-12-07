variable "region" {
  description = "AWS Region to deploy into."
  type        = string
  default     = "us-east-2"
}

variable "name_prefix" {
  description = "Prefix for every resource name."
  type        = string
  default     = "takeoff-demo"
}
