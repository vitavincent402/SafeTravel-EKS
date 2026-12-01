# NAT 고정 공인 IP. infra/는 매일 구축·삭제라 VPC 모듈이 EIP를 만들면 날마다 IP가 바뀐다.
# SOC 서버가 keeper-api에서 오는 요청을 이 IP 하나로만 허용할 때 쓴다(행동 기록 전송).
# infra/vpc.tf가 use_fixed_nat_eip=true이면 Name 태그로 찾아 NAT에 붙인다.
# 클러스터를 끈 동안에도 대기 요금이 붙어서(시간당 약 0.005달러) 12/1부터 기본값을 끔(인프라 결정).
# 끄면 EIP가 지워지고 그 IP는 되찾을 수 없다. 다시 켜면 새 IP가 나오므로 SOC 허용 목록을 다시 맞춰야 한다.
variable "fixed_nat_eip" {
  description = "NAT 고정 EIP를 유지할지. false면 지움(infra/도 use_fixed_nat_eip=false로 맞출 것)"
  type        = bool
  default     = false
}

resource "aws_eip" "nat" {
  count  = var.fixed_nat_eip ? 1 : 0
  domain = "vpc"
  tags   = { Name = "${var.name}-nat-eip" }
  # prevent_destroy는 조건으로 켜고 끌 수 없어 뺐다. 지울지는 fixed_nat_eip로 정한다
}

moved {
  from = aws_eip.nat
  to   = aws_eip.nat[0]
}

output "nat_public_ip" {
  description = "keeper-api 등이 밖으로 나갈 때 쓰는 고정 공인 IP (SOC 허용 목록용). 끄면 null"
  value       = one(aws_eip.nat[*].public_ip)
}
