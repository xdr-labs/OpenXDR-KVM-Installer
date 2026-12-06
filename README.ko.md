<h1 align="center">OpenXDR KVM Installer</h1>

<p align="center">
  <strong>Stellar Cyber OpenXDR Data Processor와 Sensor를 KVM에 자동 배포합니다.</strong>
</p>

<p align="center">
  Hardware 탐지부터 KVM/libvirt, network, storage, VM deployment까지 guided TUI로 구성합니다.
</p>

<p align="center">
  <a href="README.md">English</a> · <strong>한국어</strong> · <a href="https://kvm.xdr.ooo/ko">제품 페이지</a>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/platform-KVM-2563EB?style=flat-square" alt="KVM">
  <img src="https://img.shields.io/badge/runtime-libvirt-7C3AED?style=flat-square" alt="libvirt">
  <img src="https://img.shields.io/badge/host-Ubuntu-E95420?style=flat-square&logo=ubuntu&logoColor=white" alt="Ubuntu">
  <img src="https://img.shields.io/badge/UI-whiptail%20TUI-16A34A?style=flat-square" alt="whiptail TUI">
</p>

<p align="center">
  <strong>제품 페이지:</strong> <a href="https://kvm.xdr.ooo/ko">xdr.ooo/products/openxdr-kvm-installer</a>
</p>

---

## OpenXDR KVM 배포를 반복 가능한 절차로 만듭니다

OpenXDR KVM Installer는 Stellar Cyber OpenXDR component를 KVM hypervisor에 배포할 때 필요한 host-side 작업을 자동화합니다.

libvirt, LVM, NIC, SR-IOV/PCI passthrough, VM resource, image, reboot/resume 상태를 개별적으로 수작업하는 대신 `whiptail` 기반의 guided workflow를 제공합니다.

## Installer 종류

| Installer | 용도 |
|---|---|
| **DP-Installer.sh** | Standalone Data Processor |
| **Sensor-Installer.sh** | Standard Modular Sensor |
| **6000-Sensor-Installer.sh** | High-performance dual-VM Sensor |
| **AIO-Sensor-Installer.sh** | AIO Data Processor + Sensor 통합 배포 |

## 자동화 영역

| 영역 | 내용 |
|---|---|
| **Hardware** | CPU, memory, disk, NIC, virtualization, IOMMU 탐지 |
| **KVM Stack** | KVM/libvirt 설치 및 구성 |
| **Networking** | Management, NAT/bridge, SR-IOV, SPAN, passthrough |
| **Storage** | LVM 기반 VM storage 준비 |
| **VM Deployment** | Image acquisition, VM definition, resource calculation |
| **Performance** | CPU affinity, NUMA-aware placement, PCI passthrough |
| **Lifecycle** | 단계별 상태 저장, reboot, resume |
| **Safety** | DRY_RUN과 configuration validation |

## Architecture

```mermaid
flowchart TB
    H["Ubuntu KVM Host"] --> K["KVM / libvirt"]
    K --> DP["Data Processor<br/>DL / DA or AIO"]
    K --> S["OpenXDR Sensor"]
    N["Management / NAT"] --> DP
    N --> S
    P["SPAN / SR-IOV / PCI Passthrough"] --> S
    L["LVM Storage"] --> DP
    L --> S
```

## 빠른 시작

```bash
sudo -i
git clone https://github.com/xdr-labs/OpenXDR-KVM-Installer.git
cd OpenXDR-KVM-Installer
```

배포 대상에 맞는 installer를 실행합니다.

```bash
./DP-Installer.sh
./AIO-Sensor-Installer.sh
./Sensor-Installer.sh
./6000-Sensor-Installer.sh
```

실제 변경 전에는 **DRY_RUN을 유지한 상태에서** hardware, network, storage, version, credential 설정을 확인합니다.

Installer가 reboot을 수행한 경우 같은 installer를 다시 실행하면 저장된 state를 기준으로 다음 단계부터 이어집니다.

## 주요 요구사항

- 지원되는 Ubuntu Server 버전
- Root privilege
- BIOS의 Intel VT-x / AMD-V
- SR-IOV / PCI passthrough 사용 시 Intel VT-d / AMD-Vi
- 필요한 management/SPAN NIC
- Component image/package 다운로드를 위한 network access

Installer별 정확한 OS/resource 요구사항은 영문 상세 reference를 확인합니다.

## 문서

- **제품 페이지:** https://kvm.xdr.ooo/ko
- 전체 installer별 단계, network 구성, troubleshooting: [README.md](README.md)

---

<p align="center">
  <strong>Detect. Validate. Deploy. Resume safely after reboot.</strong>
</p>


## DP STEP 14: MinIO S3 백업 스토리지 (신규 설치)

신규 x86-64 KVM 호스트에서 STEP 14를 실행하면 공식 GitHub 릴리스의 MinIO와 mc를 자동 다운로드하고 SHA-256을 검증한 뒤 설치 및 설정합니다. GitHub에 연결할 수 있어야 합니다. HTTP 전용이며 TLS 인증서는 필요하지 않습니다.

DP 노드에서 접근 가능한 사설 IPv4, Bucket(기본 stellar-backup), Region(기본 us-east-1)을 선택합니다. S3 API 주소는 http://<host-ip>:9000이며 콘솔은 비활성화하고 loopback에 바인딩합니다. /stellar-backup에 충분한 백업 용량을 확보합니다(별도 빈 마운트 권장, 최소 여유 10 GiB). HTTP는 격리된 신뢰 네트워크에서만 사용합니다.

설치기는 전용 서비스 및 관리자/DP 계정을 만들고 Bucket 범위의 LIST/PUT/GET/DELETE를 검증합니다. 완료 후 root 계정에서 `cat /etc/xdr-minio/connection.txt` 명령으로 DP 연결 정보와 인증 키를 확인합니다. DP의 System > Data Management > Snapshot Storage Configuration에서 Backup/Restore, general_s3를 선택해 연결 정보를 등록하고 실제 백업을 별도로 검증합니다. [Stellar Cyber 6.6.x 공식 설정 문서](https://docs.stellarcyber.ai/6.6.x/Configure/DP/Data-Mgmt/Storage-External-S3-General-Config.htm)를 참고합니다.

고객사에서 KVM 호스트 관리 IP를 변경한 후 STEP 14를 다시 실행합니다. 기존 MinIO가 자동 감지되면 새로 설정한 사설 관리 IP를 입력하고, 백업/다운로드가 완료된 상태에서 서비스 재시작을 확인합니다. Bucket, 인증 키, 백업 데이터는 그대로 유지됩니다. `cat /etc/xdr-minio/connection.txt`로 새 Endpoint를 확인하여 DP와 노트북 S3 Client의 주소를 변경합니다. 설치 파일을 다시 다운로드할 필요가 없습니다.

노트북에 백업 데이터를 저장하려면 신뢰된 네트워크에서 TCP 9000에 접근 가능한 MinIO Client(mc)를 사용합니다. 다운로드 전용 ListBucket/GetObject 권한 계정을 권장합니다. 테스트용 기존 DP 키는 쓰기/삭제도 가능하므로 주의하고 쉘 히스토리에 실제 키를 남기지 않습니다. DP 백업 완료 후 Repository 쓰기 및 보존 정책에 의한 삭제 작업을 중지하고 전체 Bucket을 새 빈 로컬 폴더로 다운로드합니다.

```bash
mc alias set stellar http://<host-ip>:9000 <access-key> <secret-key> --path on
mc ls stellar/stellar-backup
mc mirror stellar/stellar-backup ./stellar-backup
```

실제 IP, 인증 키 및 사용자 지정 Bucket 이름으로 변경합니다. 개별 Snapshot 파일이나 MinIO 내부 디스크 파일이 아닌 전체 Repository를 복사하고 복사본 검증 및 복구 테스트를 별도로 수행합니다. --remove 옵션은 사용하지 않습니다. HTTP는 암호화되지 않으므로 신뢰되지 않은 네트워크에 공개하지 않습니다. 사용 후 로컬 alias를 제거하고 다운로드된 백업을 안전하게 보관합니다.

신규 설치 전용 기능입니다. 부분 설치 실패 시 관리자 점검이 필요합니다. 동일 호스트의 스토리지는 독립적인 재해 복구 스토리지를 대체하지 않습니다.
