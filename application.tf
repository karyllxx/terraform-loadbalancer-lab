provider "aws" {
  region = var.aws_region
}

data "aws_vpc" "this" {
  filter {
    name   = "tag:Name"
    values = ["${var.project_id}-vpc"]
  }
}

data "aws_subnet" "public_a" {
  vpc_id     = data.aws_vpc.this.id
  cidr_block = "10.0.1.0/24"
}

data "aws_subnet" "public_b" {
  vpc_id     = data.aws_vpc.this.id
  cidr_block = "10.0.3.0/24"
}

data "aws_security_group" "ec2_sg" {
  vpc_id = data.aws_vpc.this.id
  name   = "${var.project_id}-ec2_sg"
}

data "aws_security_group" "http_sg" {
  vpc_id = data.aws_vpc.this.id
  name   = "${var.project_id}-http_sg"
}

data "aws_security_group" "sglb" {
  vpc_id = data.aws_vpc.this.id
  name   = "${var.project_id}-sglb"
}

data "aws_ami" "al2023" {
  most_recent = true
  owners      = ["amazon"]
  filter {
    name   = "name"
    values = ["al2023-ami-*-x86_64"]
  }
}

resource "aws_launch_template" "this" {
  name          = "${var.project_id}-template"
  image_id      = data.aws_ami.al2023.id
  instance_type = "t3.micro"
  key_name      = "${var.project_id}-keypair"

  iam_instance_profile {
    name = "${var.project_id}-instance_profile"
  }

  network_interfaces {
    associate_public_ip_address = true
    delete_on_termination       = true
    security_groups             = [data.aws_security_group.ec2_sg.id, data.aws_security_group.http_sg.id]
  }

  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "optional"
  }

  user_data = base64encode(<<-EOF
              #!/bin/bash
              dnf update -y
              dnf install -y httpd jq
              systemctl enable httpd
              systemctl start httpd
              TOKEN=$(curl -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 21600")
              INSTANCE_ID=$(curl -H "X-aws-ec2-metadata-token: $TOKEN" -s http://169.254.169.254/latest/meta-data/instance-id)
              PRIVATE_IP=$(curl -H "X-aws-ec2-metadata-token: $TOKEN" -s http://169.254.169.254/latest/meta-data/local-ipv4)
              echo "This message was generated on instance $INSTANCE_ID with the following IP: $PRIVATE_IP" > /var/www/html/index.html
              EOF
  )

  tags = {
    Terraform = "true"
    Project   = var.project_id
  }
}

resource "aws_autoscaling_group" "this" {
  name                = "${var.project_id}-asg"
  desired_capacity    = 2
  min_size            = 1
  max_size            = 2
  vpc_zone_identifier = [data.aws_subnet.public_a.id, data.aws_subnet.public_b.id]

  launch_template {
    id      = aws_launch_template.this.id
    version = "$Latest"
  }

  lifecycle {
    ignore_changes = [load_balancers, target_group_arns]
  }

  tag {
    key                 = "Terraform"
    value               = "true"
    propagate_at_launch = true
  }

  tag {
    key                 = "Project"
    value               = var.project_id
    propagate_at_launch = true
  }
}

resource "aws_lb" "this" {
  name               = "${var.project_id}-loadbalancer"
  load_balancer_type = "application"
  security_groups    = [data.aws_security_group.sglb.id]
  subnets            = [data.aws_subnet.public_a.id, data.aws_subnet.public_b.id]

  tags = {
    Terraform = "true"
    Project   = var.project_id
  }
}

# Target Group
resource "aws_lb_target_group" "this" {
  name     = "${var.project_id}-tg"
  port     = 80
  protocol = "HTTP"
  vpc_id   = data.aws_vpc.this.id

  tags = {
    Terraform = "true"
    Project   = var.project_id
  }
}

# HTTP Listener
resource "aws_lb_listener" "this" {
  load_balancer_arn = aws_lb.this.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.this.arn
  }

  tags = {
    Terraform = "true"
    Project   = var.project_id
  }
}

# ASG Attachment
resource "aws_autoscaling_attachment" "this" {
  autoscaling_group_name = aws_autoscaling_group.this.id
  lb_target_group_arn    = aws_lb_target_group.this.arn
}