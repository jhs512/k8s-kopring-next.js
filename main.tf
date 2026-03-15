terraform {
  // aws 라이브러리 불러옴
  required_providers {
    aws = {
      source = "hashicorp/aws"
    }
  }
}

# AWS 설정 시작
provider "aws" {
  region = var.region
}
# AWS 설정 끝

# VPC 설정 시작
resource "aws_vpc" "vpc_1" {
  cidr_block = "10.0.0.0/16"

  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name = "${var.prefix}-vpc-1"
  }
}

resource "aws_subnet" "subnet_1" {
  vpc_id                  = aws_vpc.vpc_1.id
  cidr_block              = "10.0.0.0/24"
  availability_zone       = "${var.region}a"
  map_public_ip_on_launch = true

  tags = {
    Name = "${var.prefix}-subnet-1"
  }
}

resource "aws_subnet" "subnet_2" {
  vpc_id                  = aws_vpc.vpc_1.id
  cidr_block              = "10.0.1.0/24"
  availability_zone       = "${var.region}b"
  map_public_ip_on_launch = true

  tags = {
    Name = "${var.prefix}-subnet-2"
  }
}

resource "aws_internet_gateway" "igw_1" {
  vpc_id = aws_vpc.vpc_1.id

  tags = {
    Name = "${var.prefix}-igw-1"
  }
}

resource "aws_route_table" "rt_1" {
  vpc_id = aws_vpc.vpc_1.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.igw_1.id
  }

  tags = {
    Name = "${var.prefix}-rt-1"
  }
}

resource "aws_route_table_association" "association_1" {
  subnet_id      = aws_subnet.subnet_1.id
  route_table_id = aws_route_table.rt_1.id
}

resource "aws_route_table_association" "association_2" {
  subnet_id      = aws_subnet.subnet_2.id
  route_table_id = aws_route_table.rt_1.id
}

resource "aws_security_group" "sg_1" {
  name = "${var.prefix}-sg-1"

  ingress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  vpc_id = aws_vpc.vpc_1.id

  tags = {
    Name = "${var.prefix}-sg-1"
  }
}
# VPC 설정 끝

# EC2 설정 시작

# EC2 역할 생성
resource "aws_iam_role" "ec2_role_1" {
  name = "${var.prefix}-ec2-role-1"

  # 이 역할에 대한 신뢰 정책 설정. EC2 서비스가 이 역할을 가정할 수 있도록 설정
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = "sts:AssumeRole"
        Principal = {
          Service = "ec2.amazonaws.com"
        }
        Effect = "Allow"
      }
    ]
  })
}

# EC2 역할에 AmazonS3FullAccess 정책을 부착
resource "aws_iam_role_policy_attachment" "s3_full_access" {
  role       = aws_iam_role.ec2_role_1.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonS3FullAccess"
}

# EC2 역할에 최신 SSM 정책을 부착
resource "aws_iam_role_policy_attachment" "ec2_ssm" {
  role       = aws_iam_role.ec2_role_1.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

# IAM 인스턴스 프로파일 생성
resource "aws_iam_instance_profile" "instance_profile_1" {
  name = "${var.prefix}-instance-profile-1"
  role = aws_iam_role.ec2_role_1.name
}

# K8s 조인 토큰 공유용 S3 버킷
resource "aws_s3_bucket" "k8s_join_bucket" {
  bucket_prefix = "${var.prefix}-k8s-join-"
  force_destroy = true

  tags = {
    Name = "${var.prefix}-k8s-join"
  }
}

# 최신 Amazon Linux AMI 조회
data "aws_ssm_parameter" "amazon_linux_ami" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

# 마스터 고정 프라이빗 IP
locals {
  master_private_ip = "10.0.0.10"
}

# EC2 부트스트랩 스크립트 정의
locals {

  # 공통 K8s 설치 스크립트
  k8s_base = <<-BASE_EOF
#!/bin/bash
set -euxo pipefail

LOG_FILE="/var/log/bootstrap.log"
exec > >(tee -a $LOG_FILE) 2>&1

echo "BOOTSTRAP START"

# 타임존 설정
timedatectl set-timezone Asia/Seoul

# swap 비활성화 (K8s 요구사항)
swapoff -a
sed -i '/swap/d' /etc/fstab

# containerd 설치 (docker 패키지에 포함)
dnf install -y docker

# containerd SystemdCgroup 설정
containerd config default > /etc/containerd/config.toml
sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
systemctl enable containerd
systemctl restart containerd

# 쿠버네티스 레포 설정
cat <<'REPO_EOF' | tee /etc/yum.repos.d/kubernetes.repo
[kubernetes]
name=Kubernetes
baseurl=https://pkgs.k8s.io/core:/stable:/v1.33/rpm/
enabled=1
gpgcheck=1
gpgkey=https://pkgs.k8s.io/core:/stable:/v1.33/rpm/repodata/repomd.xml.key
exclude=kubelet kubeadm kubectl cri-tools kubernetes-cni
REPO_EOF

# SELinux 비활성화
setenforce 0 || true
sed -i 's/^SELINUX=enforcing$/SELINUX=permissive/' /etc/selinux/config || true

# IP 포워딩 및 브릿지 네트워크 설정 (K8s 요구사항)
cat <<'SYSCTL_EOF' > /etc/sysctl.d/k8s.conf
net.ipv4.ip_forward = 1
net.bridge.bridge-nf-call-iptables = 1
net.bridge.bridge-nf-call-ip6tables = 1
SYSCTL_EOF
modprobe br_netfilter
sysctl --system

# kubelet, kubeadm, kubectl 설치
dnf install -y kubelet kubeadm kubectl --disableexcludes=kubernetes
systemctl enable --now kubelet

BASE_EOF

  # 마스터 노드 부트스트랩 (ec2-001)
  ec2_master_bootstrap = <<-MASTER_EOF
${local.k8s_base}
hostnamectl set-hostname ec2-001

# kubeadm 초기화
mkdir -p /kube

kubeadm init \
  --control-plane-endpoint="${local.master_private_ip}:6443" \
  --pod-network-cidr=10.10.0.0/16 \
  -v=5

# kubectl 설정
mkdir -p /root/.kube
cp /etc/kubernetes/admin.conf /root/.kube/config
export KUBECONFIG=/root/.kube/config

# API 서버 준비 대기 (kubeadm init 직후 API 서버가 완전히 뜨기까지 대기)
echo "API 서버 준비 대기 중..."
until kubectl get nodes &>/dev/null; do
  sleep 5
done
echo "API 서버 준비 완료"

# 칼리코 오퍼레이터 설치
kubectl create -f https://raw.githubusercontent.com/projectcalico/calico/v3.29.1/manifests/tigera-operator.yaml

# 칼리코 리소스 설정
cat <<'CALICO_EOF' > /kube/calico-resources.yaml
apiVersion: operator.tigera.io/v1
kind: Installation
metadata:
  name: default
spec:
  calicoNetwork:
    bgp: Disabled
    ipPools:
    - cidr: 10.10.0.0/16
      encapsulation: VXLAN
---
apiVersion: operator.tigera.io/v1
kind: APIServer
metadata:
  name: default
spec: {}
CALICO_EOF

kubectl create -f /kube/calico-resources.yaml

# 노드 준비 대기
echo "노드 준비 대기 중..."
while ! kubectl get nodes | grep -q " Ready"; do
  sleep 10
done
sleep 30

# kubectl 자동완성 설정
dnf install -y bash-completion
kubectl completion bash | tee /etc/bash_completion.d/kubectl > /dev/null
echo 'alias k=kubectl' >> /root/.bashrc
echo 'complete -o default -F __start_kubectl k' >> /root/.bashrc

# GitHub 레지스트리 시크릿 생성
kubectl create secret docker-registry github-registry-secret \
  --docker-server=ghcr.io \
  --docker-username='${var.github_access_token_1_owner}' \
  --docker-password='${var.github_access_token_1}' \
  --docker-email='admin@npm.com'

# 인프라 서비스 배치 노드 설정 (var.infra_node = ${var.infra_node})
INFRA_NODE="${var.infra_node}"

# npmplus 매니페스트 생성 및 적용
mkdir -p /kube/npmplus
cat <<NPM_EOF > /kube/npmplus/npmplus.yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: npmplus-1-deployment
spec:
  selector:
    matchLabels:
      app: npmplus-1
  template:
    metadata:
      labels:
        app: npmplus-1
    spec:
      nodeSelector:
        kubernetes.io/hostname: $INFRA_NODE
      tolerations:
      - key: node-role.kubernetes.io/control-plane
        operator: Exists
        effect: NoSchedule
      containers:
      - image: zoeyvid/npmplus:latest
        name: npmplus-1
        ports:
        - containerPort: 80
          hostPort: 80
        - containerPort: 443
          hostPort: 443
        - containerPort: 81
          hostPort: 81
        env:
        - name: TZ
          value: "Asia/Seoul"
        - name: INITIAL_ADMIN_EMAIL
          value: "admin@npm.com"
        - name: INITIAL_ADMIN_PASSWORD
          value: "${var.password_1}"
        volumeMounts:
        - name: data
          mountPath: /data
      volumes:
      - name: data
        hostPath:
          path: /data/$INFRA_NODE/npmplus-1
          type: DirectoryOrCreate
NPM_EOF

kubectl apply -f /kube/npmplus/npmplus.yaml

# postgresql 매니페스트 생성 및 적용
mkdir -p /kube/pg
cat <<PG_EOF > /kube/pg/pg.yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: pg-1-deployment
spec:
  selector:
    matchLabels:
      app: pg-1
  strategy:
    type: Recreate
  template:
    metadata:
      labels:
        app: pg-1
    spec:
      nodeSelector:
        kubernetes.io/hostname: $INFRA_NODE
      tolerations:
      - key: node-role.kubernetes.io/control-plane
        operator: Exists
        effect: NoSchedule
      containers:
      - name: pg-1
        image: jangka512/pgj:latest
        env:
        - name: TZ
          value: "Asia/Seoul"
        - name: POSTGRES_USER
          value: "postgres"
        - name: POSTGRES_PASSWORD
          value: "${var.password_1}"
        - name: POSTGRES_DATABASE
          value: "postgres"
        - name: POSTGRES_DATABASES
          value: "${var.app_1_db_name}"
        ports:
        - containerPort: 5432
          hostPort: 5432
        volumeMounts:
        - name: data
          mountPath: /var/lib/postgresql
      volumes:
      - name: data
        hostPath:
          path: /data/$INFRA_NODE/pg-1
          type: DirectoryOrCreate
---
apiVersion: v1
kind: Service
metadata:
  name: pg-1-service
spec:
  selector:
    app: pg-1
  ports:
  - port: 5432
    targetPort: 5432
PG_EOF

kubectl apply -f /kube/pg/pg.yaml

# redis 매니페스트 생성 및 적용 (메모리 리밋 + LRU 정책 필수)
mkdir -p /kube/redis
cat <<REDIS_EOF > /kube/redis/redis.yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: redis-1-deployment
spec:
  selector:
    matchLabels:
      app: redis-1
  strategy:
    type: Recreate
  template:
    metadata:
      labels:
        app: redis-1
    spec:
      nodeSelector:
        kubernetes.io/hostname: $INFRA_NODE
      tolerations:
      - key: node-role.kubernetes.io/control-plane
        operator: Exists
        effect: NoSchedule
      containers:
      - name: redis-1
        image: redis:latest
        command: ["redis-server"]
        args:
        - "--requirepass"
        - "${var.password_1}"
        - "--maxmemory"
        - "256mb"
        - "--maxmemory-policy"
        - "allkeys-lru"
        env:
        - name: TZ
          value: "Asia/Seoul"
        ports:
        - containerPort: 6379
          hostPort: 6379
        volumeMounts:
        - name: data
          mountPath: /data
      volumes:
      - name: data
        hostPath:
          path: /data/$INFRA_NODE/redis-1
          type: DirectoryOrCreate
---
apiVersion: v1
kind: Service
metadata:
  name: redis-1-service
spec:
  selector:
    app: redis-1
  ports:
  - port: 6379
    targetPort: 6379
REDIS_EOF

kubectl apply -f /kube/redis/redis.yaml

# 조인 토큰 S3 버킷 이름 저장
echo '${aws_s3_bucket.k8s_join_bucket.id}' > /etc/k8s-s3-bucket

# 조인 명령어 생성 후 S3에 업로드
JOIN_CMD=$(kubeadm token create --print-join-command)
aws s3 cp - s3://${aws_s3_bucket.k8s_join_bucket.id}/join-command.txt <<< "$JOIN_CMD"

# 조인 토큰 자동 갱신 스크립트 (1시간마다, 나중에 워커 추가해도 토큰 유효)
cat <<'TOKEN_EOF' > /usr/local/bin/k8s-refresh-token.sh
#!/bin/bash
export KUBECONFIG=/root/.kube/config
BUCKET=$(cat /etc/k8s-s3-bucket)
JOIN_CMD=$(kubeadm token create --print-join-command 2>/dev/null)
if [ -n "$JOIN_CMD" ]; then
  aws s3 cp - "s3://$BUCKET/join-command.txt" <<< "$JOIN_CMD"
fi
TOKEN_EOF
chmod +x /usr/local/bin/k8s-refresh-token.sh
echo "0 * * * * root /usr/local/bin/k8s-refresh-token.sh" >> /etc/crontab

# NotReady 노드 자동 제거 스크립트 (2분마다, 5분 이상 NotReady 지속 시에만 제거)
mkdir -p /var/lib/k8s-cleanup
cat <<'CLEANUP_EOF' > /usr/local/bin/k8s-cleanup.sh
#!/bin/bash
export KUBECONFIG=/root/.kube/config
STATE_DIR="/var/lib/k8s-cleanup"
GRACE_SECONDS=300

NOT_READY_NODES=$(kubectl get nodes --no-headers 2>/dev/null | grep " NotReady " | awk '{print $1}')
READY_NODES=$(kubectl get nodes --no-headers 2>/dev/null | grep -v " NotReady " | awk '{print $1}')

# Ready로 복구된 노드는 타임스탬프 파일 삭제
for node in $READY_NODES; do
  rm -f "$STATE_DIR/$node"
done

for node in $NOT_READY_NODES; do
  # 최초 NotReady 감지 시 타임스탬프 기록
  if [ ! -f "$STATE_DIR/$node" ]; then
    date +%s > "$STATE_DIR/$node"
    echo "$node: NotReady 최초 감지, $${GRACE_SECONDS}초 대기 시작"
    continue
  fi

  # 경과 시간 확인
  FIRST_SEEN=$(cat "$STATE_DIR/$node")
  NOW=$(date +%s)
  ELAPSED=$((NOW - FIRST_SEEN))

  if [ $ELAPSED -ge $GRACE_SECONDS ]; then
    echo "$node: NotReady $${ELAPSED}초 경과, 클러스터에서 제거"
    kubectl drain "$node" --ignore-daemonsets --delete-emptydir-data --force --timeout=30s 2>/dev/null || true
    kubectl delete node "$node" 2>/dev/null
    rm -f "$STATE_DIR/$node"
  else
    echo "$node: NotReady $${ELAPSED}초 경과, 아직 대기 중 ($${GRACE_SECONDS}초 필요)"
  fi
done
CLEANUP_EOF
chmod +x /usr/local/bin/k8s-cleanup.sh
echo "*/2 * * * * root /usr/local/bin/k8s-cleanup.sh" >> /etc/crontab

echo "BOOTSTRAP DONE"
MASTER_EOF

  # 워커 노드 클러스터 편입 스크립트
  worker_join_script = <<-JOIN_EOF

# 마스터에서 조인 명령어 대기 후 클러스터 편입
echo "마스터 조인 명령어 대기 중..."
while true; do
  if aws s3 cp s3://${aws_s3_bucket.k8s_join_bucket.id}/join-command.txt /tmp/join-command.txt 2>/dev/null; then
    break
  fi
  echo "조인 명령어 아직 없음, 15초 후 재시도..."
  sleep 15
done

JOIN_CMD=$(cat /tmp/join-command.txt)
echo "클러스터 조인 중..."
eval "$JOIN_CMD"

echo "BOOTSTRAP DONE"
JOIN_EOF
}

# 마스터 노드 (ec2-001, 고정, K8s CP + NPMplus)
resource "aws_instance" "ec2_001" {
  ami                    = data.aws_ssm_parameter.amazon_linux_ami.value
  instance_type          = "t3.large"
  subnet_id              = aws_subnet.subnet_1.id
  private_ip             = local.master_private_ip
  vpc_security_group_ids = [aws_security_group.sg_1.id]
  associate_public_ip_address = true

  iam_instance_profile = aws_iam_instance_profile.instance_profile_1.name

  root_block_device {
    volume_type = "gp3"
    volume_size = 30
  }

  user_data = local.ec2_master_bootstrap

  tags = {
    Name = "${var.prefix}-ec2-001"
  }
}

# 워커 노드 (ec2-002, 고정, PG + Redis + Spring Boot)
resource "aws_instance" "ec2_002" {
  ami                    = data.aws_ssm_parameter.amazon_linux_ami.value
  instance_type          = "t3.large"
  subnet_id              = aws_subnet.subnet_2.id
  vpc_security_group_ids = [aws_security_group.sg_1.id]
  associate_public_ip_address = true

  iam_instance_profile = aws_iam_instance_profile.instance_profile_1.name

  root_block_device {
    volume_type = "gp3"
    volume_size = 30
  }

  user_data = <<-WORKER_EOF
${local.k8s_base}
hostnamectl set-hostname ec2-002
${local.worker_join_script}
WORKER_EOF

  tags = {
    Name = "${var.prefix}-ec2-002"
  }
}
# EC2 설정 끝

# 출력 설정 시작
output "ec2_001_public_ip" {
  value       = aws_instance.ec2_001.public_ip
  description = "마스터 노드 퍼블릭 IP (K8s CP + NPMplus)"
}

output "ec2_002_public_ip" {
  value       = aws_instance.ec2_002.public_ip
  description = "워커 노드 퍼블릭 IP (PG + Redis + Spring Boot)"
}

output "npm_admin_url" {
  value       = "http://${aws_instance.ec2_001.public_ip}:81"
  description = "NPMplus 관리자 페이지"
}
# 출력 설정 끝
