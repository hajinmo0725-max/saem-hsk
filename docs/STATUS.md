# 진행 상황

두 프로젝트의 진행 상황, 확인된 사실, 다음 할 일은 한 문서에서 함께 관리한다.
[gongjeong-hsk 레포의 docs/STATUS.md](https://github.com/hajinmo0725-max/gongjeong-hsk/blob/main/docs/STATUS.md)를 본다.

이 레포(1안 Saem)의 현재 상태는 다음과 같다.

- `RangeVault` 컨트랙트와 테스트 26개가 완료되었다.
- 배포 스크립트(`script/Deploy.s.sol`)와 에이전트(`agent/run.py`)가 완료되었다.
- 로컬 체인에서 실제 Uniswap V3 코드로 전체 흐름을 검증했다 (`script/local/e2e.sh`).
- 메인넷 배포는 사용자가 `deploy` 워크플로를 실행해야 진행된다. 필요한 시크릿은 `DEPLOYER_KEY`와 `AGENT_KEY`다.
- 대시보드는 아직 만들지 않았다.

## 수익에 대한 사실

풀 전체의 수수료 수입은 최근 45일 평균으로 하루 약 4.7 USDT다. 금고에 50 USDT를 넣고 ±1.2% 구간을 운영하면
금고가 받는 몫은 하루 몇 센트 수준이다. 이 프로젝트는 수익 규모가 아니라 구조를 보여 준다.
스왑하는 에이전트는 거래할 때마다 0.3%를 내고, 이 에이전트는 그 수수료를 받는 쪽에 선다.
