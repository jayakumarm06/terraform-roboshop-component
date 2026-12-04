resource "aws_instance" "main" {
  ami                    = local.ami_id
  instance_type          = "t3.micro"
  subnet_id              = local.private_subnet_id
  vpc_security_group_ids = [local.sg_id]
  iam_instance_profile   = aws_iam_instance_profile.bastion.name

  tags = merge(
    local.common_tags,
    {
      Name = "${local.common_name}-${var.component}"
    }
  )
}
resource "terraform_data" "main" {
  triggers_replace = [
    aws_instance.main.id
  ]
  connection {
    type     = "ssh"
    user     = "ec2-user"
    password = "DevOps321"
    host     = aws_instance.main.private_ip
  }
  provisioner "file" {
    source      = "bootstrap.sh"
    destination = "/tmp/bootstrap.sh"
  }

  provisioner "remote-exec" {
    inline = [
      "chmod +x /tmp/bootstrap.sh",
      "sudo sh /tmp/bootstrap.sh ${var.component} ${var.environment} ${var.app_version}"

    ]
  }
}

#stop the instance to prepare the AMI
#Note: here 3rd resource is not dependent on 2nd resource that is why we are creating dependncy here
resource "aws_ec2_instance_state" "main" {
  instance_id = aws_instance.main.id
  state       = "stopped"

  depends_on = [terraform_data.main]
}

## creating the AMI catalogue
resource "aws_ami_from_instance" "main" {
  name               = "${local.common_name}-${var.component}-${var.app_version}-${aws_instance.main.id}" #roboshop-dev-catalogue-v4-instance_id
  source_instance_id = aws_instance.main.id

  depends_on = [aws_ec2_instance_state.main]
  tags = merge(
    local.common_tags,
    {
      Name = "${local.common_name}-${var.component}-${var.app_version}-${aws_instance.main.id}" #roboshop-dev-catalogue-v4-instance_id
    }
  )
}

#launch Template
resource "aws_launch_template" "main" {
  name = "${local.common_name}-${var.component}"


  image_id                             = aws_ami_from_instance.main.id
  instance_initiated_shutdown_behavior = "terminate"

  instance_type = "t3.micro"

  vpc_security_group_ids = [local.sg_id]
  update_default_version = true

  tag_specifications {
    resource_type = "instance"

    tags = merge(
      local.common_tags,
      {
        Name = "${local.common_name}-${var.component}"
      }
    )
  }
  tag_specifications {
    resource_type = "volume"

    tags = merge(
      local.common_tags,
      {
        Name = "${local.common_name}-${var.component}"
      }
    )
  }
}

#target_group
resource "aws_lb_target_group" "main" {
  name                 = "${local.common_name}-${var.component}"
  port                 = var.component == "frontend" ? 80 : 8080
  protocol             = "HTTP"
  vpc_id               = local.vpc_id
  deregistration_delay = 10

  health_check {
    healthy_threshold   = 2
    unhealthy_threshold = 2
    interval            = 10
    matcher             = "200-299"
    path                = var.component == "frontend" ? "/" : "/health"
    port                = var.component == "frontend" ? 80 : 8080
    protocol            = "HTTP"
    timeout             = 5
  }
}

#autoscaling group
resource "aws_autoscaling_group" "main" {
  name                      = "${local.common_name}-${var.component}"
  max_size                  = 5   #autoscaling can create max upto 5 instances
  min_size                  = 1   # All the time,it should maintain atleast 1
  health_check_grace_period = 120 #120 sec ,autoscaling will not do healtchecks
  health_check_type         = "ELB"
  desired_capacity          = 1
  force_delete              = true
  launch_template {
    id      = aws_launch_template.main.id
    version = "$Latest"
  }
  vpc_zone_identifier = local.private_subnet_ids
  target_group_arns   = [aws_lb_target_group.main.arn]

  instance_refresh {
    strategy = "Rolling"
    preferences {
      min_healthy_percentage = 50
    }
    triggers = ["launch_template"]
  }

  dynamic "tag" {
    for_each = merge(
      local.common_tags,
      {
        Name = "${local.common_name}-${var.component}"
      }
    )
    content {
      key                 = tag.key
      value               = tag.value
      propagate_at_launch = true
    }

  }

  timeouts {
    delete = "15m" #autoscaling to create the instance are not if itis failed the the limit 15mins
  }

}

#autoscaling policy

resource "aws_autoscaling_policy" "main" {
  name                   = "${local.common_name}-${var.component}"
  autoscaling_group_name = aws_autoscaling_group.main.name
  policy_type            = "TargetTrackingScaling"

  target_tracking_configuration {
    predefined_metric_specification {
      predefined_metric_type = "ASGAverageCPUUtilization"
    }

    target_value = 75.0
  }

}

#listner_rule
# Note:1: while created catalogue doesnt create listeners rule 
# 2:->catalogue targetgroup created then autoscaling instance launche the target group  then you created listener rules

resource "aws_lb_listener_rule" "main" {

  listener_arn = local.alb_listener_arn

  priority = var.rule_priority

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.main.arn
  }

  condition {
    host_header {
      values = [local.host_header] #roboshop-dev.dawsecopai.online -> frontend *.backend-alb-dev.dawsecopai.online
    }
  }
}

#Already stopped instance there now delete/terminate the instance

# aws ec2 terminate-instances --instance-ids i-0123456789abcdef0
resource "terraform_data" "main_delete" {
  triggers_replace = [
    aws_instance.main.id
  ]
  depends_on = [aws_autoscaling_policy.main]

  provisioner "local-exec" {
    command = "aws ec2 terminate-instances --instance-ids ${aws_instance.main.id}"

  }
}
