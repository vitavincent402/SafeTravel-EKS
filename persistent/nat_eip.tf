# NAT 고정 공인 IP. infra/는 매일 구축·삭제라 VPC 모듈이 EIP를 만들면 날마다 IP가 바뀐다.
# SOC 서버가 keeper-api에서 오는 요청을 이 IP 하나로만 허용하므로(행동 기록 전송) 여기서 유지한다.
# infra/vpc.tf가 Name 태그로 찾아 NAT에 붙인다. 클러스터를 끈 동안에는 EIP 대기 요금이 붙는다(시간당 약 0.005달러).
resource "aws_eip" "nat" {
  domain = "vpc"
  tags   = { Name = "${var.name}-nat-eip" }

  lifecycle {
    prevent_destroy = true # 지우면 IP가 바뀌어 SOC 허용 목록을 다시 맞춰야 한다
  }
}

output "nat_public_ip" {
  description = "keeper-api 등이 밖으로 나갈 때 쓰는 고정 공인 IP (SOC 허용 목록용)"
  value       = aws_eip.nat.public_ip
}
