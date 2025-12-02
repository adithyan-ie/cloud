############################################
# Provider & Variables
############################################
terraform {
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.54"
    }
  }
  required_version = ">= 1.2.0"
}

provider "azurerm" {
  features {}
  subscription_id = "1fec8d71-d7be-4aaa-9e55-ec2315ffc42a"
  use_cli = true
}

variable "location" {
  description = "Azure region"
  type        = string
  default     = "spaincentral"
}

# variable "admin_ssh_key" {
#   description = "SSH public key"
#   type        = string
# }

############################################
# Resource Group
############################################

resource "tls_private_key" "vmss_ssh" {
  algorithm = "RSA"
  rsa_bits  = 2048
}

resource "azurerm_resource_group" "main" {
  name     = "tf-rg"
  location = var.location
}

############################################
# Networking (VNet + Subnets + Public IP)
############################################

resource "azurerm_virtual_network" "vnet" {
  name                = "tf-vnet"
  address_space       = ["10.0.0.0/16"]
  location            = var.location
  resource_group_name = azurerm_resource_group.main.name
}

resource "azurerm_subnet" "public_a" {
  name                 = "public-a"
  resource_group_name  = azurerm_resource_group.main.name
  virtual_network_name = azurerm_virtual_network.vnet.name
  address_prefixes     = ["10.0.1.0/24"]
}

resource "azurerm_subnet" "public_b" {
  name                 = "public-b"
  resource_group_name  = azurerm_resource_group.main.name
  virtual_network_name = azurerm_virtual_network.vnet.name
  address_prefixes     = ["10.0.2.0/24"]
}

############################################
# Network Security Groups
############################################

# Application Gateway NSG (HTTP 80 from anywhere)
resource "azurerm_network_security_group" "agw_nsg" {
  name                = "agw-nsg"
  location            = var.location
  resource_group_name = azurerm_resource_group.main.name

  security_rule {
    name                       = "allow-http"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "80"
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }
}

# VM NSG (Only allow 80 from Application Gateway)
resource "azurerm_network_security_group" "vm_nsg" {
  name                = "vm-nsg"
  location            = var.location
  resource_group_name = azurerm_resource_group.main.name

  security_rule {
    name                       = "from-agw"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "80"
    source_address_prefix      = "AzureLoadBalancer"
    destination_address_prefix = "*"
  }
}

############################################
# Application Gateway Public IP
############################################
resource "azurerm_public_ip" "agw_pip" {
  name                = "agw-pip"
  resource_group_name = azurerm_resource_group.main.name
  location            = var.location
  allocation_method   = "Static"
  sku                 = "Standard"
}

############################################
# Application Gateway (Equivalent to ALB)
############################################
resource "azurerm_application_gateway" "agw" {
  name                = "tf-agw"
  resource_group_name = azurerm_resource_group.main.name
  location            = var.location
  sku {
    name     = "Basic"
    tier     = "Basic"
    capacity = 2
  }

  gateway_ip_configuration {
    name      = "gw-ip-config"
    subnet_id = azurerm_subnet.public_a.id
  }

  frontend_ip_configuration {
    name                 = "frontend-ip"
    public_ip_address_id = azurerm_public_ip.agw_pip.id
  }

  frontend_port {
    name = "port-80"
    port = 80
  }

  backend_address_pool {
    name = "backend-pool"
  }

  backend_http_settings {
    name                  = "backend-http"
    cookie_based_affinity = "Disabled"
    port                  = 80
    protocol              = "Http"
    request_timeout       = 30
  }

  http_listener {
    name                           = "listener"
    frontend_ip_configuration_name = "frontend-ip"
    frontend_port_name             = "port-80"
    protocol                       = "Http"
  }

  request_routing_rule {
    name                       = "rule1"
    priority                   = 100
    rule_type                  = "Basic"
    http_listener_name         = "listener"
    backend_address_pool_name  = "backend-pool"
    backend_http_settings_name = "backend-http"
  }
}

############################################
# VM Scale Set (Equivalent to Launch Template + ASG)
############################################
resource "azurerm_linux_virtual_machine_scale_set" "vmss" {
  name                = "tf-vmss"
  resource_group_name = azurerm_resource_group.main.name
  location            = var.location
  sku                 = "Standard_B1s"
  instances           = 2
  admin_username      = "azureuser"
  upgrade_mode        = "Automatic"

  source_image_reference {
    publisher = "Canonical"
    offer     = "0001-com-ubuntu-server-jammy"
    sku       = "22_04-lts"
    version   = "latest"
  }

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = "Standard_LRS"
    disk_size_gb         = 30
  }

  admin_ssh_key {
    username   = "azureuser"
    #public_key = var.admin_ssh_key
    public_key = tls_private_key.vmss_ssh.public_key_openssh
  }

  network_interface {
    name    = "vmss-nic"
    primary = true

    ip_configuration {
      name    = "internal"
      primary = true
      subnet_id = azurerm_subnet.public_b.id

      application_gateway_backend_address_pool_ids = [
        for pool in azurerm_application_gateway.agw.backend_address_pool : pool.id
        if pool.name == "backend-pool"
      ]
    }

    network_security_group_id = azurerm_network_security_group.vm_nsg.id
  }

  custom_data = base64encode(<<EOF
#!/bin/bash
apt update -y
apt install -y apache2
echo "Hello from Azure VMSS" > /var/www/html/index.html
systemctl enable apache2
systemctl start apache2
EOF
  )
}


############################################
# Autoscale Rules (Equivalent to CloudWatch Alarms)
############################################
resource "azurerm_monitor_autoscale_setting" "autoscale" {
  name                = "tf-autoscale"
  resource_group_name = azurerm_resource_group.main.name
  location            = var.location
  target_resource_id  = azurerm_linux_virtual_machine_scale_set.vmss.id

  profile {
    name = "default"

    capacity {
      default = 2
      minimum = 2
      maximum = 4
    }

    rule {
      metric_trigger {
        metric_name        = "Percentage CPU"
        metric_resource_id = azurerm_linux_virtual_machine_scale_set.vmss.id
        operator           = "GreaterThan"
        statistic          = "Average"
        threshold          = 70
        time_aggregation   = "Average"
        time_grain         = "PT1M"
        time_window        = "PT2M"
      }
      scale_action {
        direction = "Increase"
        type      = "ChangeCount"
        value     = "1"
        cooldown  = "PT5M"
      }
    }

    rule {
      metric_trigger {
        metric_name        = "Percentage CPU"
        metric_resource_id = azurerm_linux_virtual_machine_scale_set.vmss.id
        operator           = "LessThan"
        statistic          = "Average"
        threshold          = 20
        time_aggregation   = "Average"
        time_grain         = "PT1M"
        time_window        = "PT5M"
      }
      scale_action {
        direction = "Decrease"
        type      = "ChangeCount"
        value     = "1"
        cooldown  = "PT5M"
      }
    }
  }
}

############################################
# Outputs
############################################
output "application_gateway_public_ip" {
  value = azurerm_public_ip.agw_pip.ip_address
}
