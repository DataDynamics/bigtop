# SOOP Bigtop 재빌드 절차 (Hadoop 3.5.0 기준)

2026-12-24에 실제로 성공한 절차를 그대로 적은 문서입니다. 대상 OS는 Rocky Linux 9(RPM)입니다. EL8(RHEL 8 호환)용 빌드는 12절에 따로 적었습니다.

## 1. 빌드 대상 버전

| 구성 요소 | 버전 | 비고 |
|---|---|---|
| Hadoop | 3.5.0 | jar가 Java 17 바이트코드라 JDK 17 필수 |
| ZooKeeper | 3.8.4 | |
| HBase | 2.6.7 | 2.6.5는 Hadoop 3.5.0에서 컴파일 실패 |
| Tez | 0.10.5 | |
| Hive | 4.1.0 | 4.0.1은 Java 8 타깃, 4.2.x는 Java 21 타깃이라 제외 |
| Spark | 4.1.4 | Scala 2.13.17. Iceberg 1.12.0에 Spark 4.1용 런타임이 있어서 선택 |
| Flink | 1.20.1 | |
| bigtop-utils, bigtop-groovy 3.0.25, bigtop-jsvc 1.4.0 | Bigtop master 값 | |

Bigtop으로 빌드하지 않는 것: Kafka 3.7.0(기존 외부 브로커), Iceberg 1.12.0(런타임 jar 사용), Trino 484.

## 2. 경로

| 경로 | 용도 |
|---|---|
| `/root/projects/bigtop` | Bigtop 소스(버전 관리). 브랜치 `soop-3.7-hadoop-3.5` (수정은 여기서만 한다) |
| `/root/projects/bigtop/soop-build` | 이 문서와 보조 파일 원본: `Dockerfile.slaves`, `run-builds2.sh`, `containerd.toml` |
| `/data1/projects/soop-bigtop/ws/bigtop` | 빌드용 복사본. 컨테이너에 `/ws/bigtop`으로 마운트 |
| `/data1/projects/soop-bigtop/ws/bigtop/output` | 완성된 RPM |
| `/data1/projects/soop-bigtop/ws/logs` | 컴포넌트별 로그와 `status.txt` |
| `/data1/projects/soop-bigtop/m2` | Maven 로컬 저장소 (컨테이너의 `~jenkins/.m2`) |
| `/data1/projects/soop-bigtop/dockerd` | 빌드 전용 containerd/dockerd 데이터와 소켓 |

## 3. 절대 하지 말 것

1. **호스트의 기본 Docker를 건드리지 않는다.** `/var/lib/docker`는 `/` 파티션(여유 수 GB)에 있고 컨테이너 100여 개가 돌고 있다. 재시작, data-root 이동, `docker system prune` 모두 금지.
2. **빌드 전용 dockerd를 `--containerd` 없이 띄우지 않는다.** 없으면 시스템 containerd에 붙어서 기본 Docker와 이미지 저장소를 공유하게 된다. 반드시 전용 containerd를 먼저 띄운다.
3. **`docker` 명령에 `-H`를 빼먹지 않는다.** 빼면 기본 Docker에 명령이 간다. 아래 `DK` 변수를 쓴다.
4. **Docker Hub의 `bigtop/slaves:trunk-*` 이미지를 그대로 쓰지 않는다.** Hadoop 3.5.0용 툴체인(Boost, Protobuf, Abseil, Doxygen)이 빠져 있을 수 있다. master 소스로 직접 만든다.
5. **종료 코드를 `echo "... exit=$?"` 형태로 찍지 않는다.** 같은 줄에 `$(date)`가 있으면 항상 0이 찍힌다. `rc=$?`로 먼저 받는다(`run-builds2.sh`는 이미 그렇게 되어 있다).
6. **`status.txt`의 exit=0만 믿지 않는다.** 로그의 `BUILD SUCCESSFUL`과 RPM 개수로 확인한다(7절).

## 4. 준비

### 4.1 빌드 전용 Docker 띄우기

이미 떠 있는지 먼저 확인한다.

```bash
B=/data1/projects/soop-bigtop
DK="docker -H unix://$B/dockerd/docker.sock"
$DK info --format '{{.DockerRootDir}}'   # /data1/projects/soop-bigtop/dockerd/data 가 나와야 한다
```

안 떠 있으면 containerd, dockerd 순서로 띄운다(각각 별도 터미널이나 백그라운드로).

```bash
containerd --config $B/dockerd/containerd.toml   # 원본: soop-build/containerd.toml

dockerd --containerd $B/dockerd/containerd.sock \
  --data-root $B/dockerd/data --exec-root $B/dockerd/exec \
  --pidfile $B/dockerd/dockerd.pid --host unix://$B/dockerd/docker.sock \
  --iptables=false --ip6tables=false --bridge=none --ip-forward=false --ip-masq=false
```

네트워크 규칙을 건드리지 않도록 브리지를 껐으므로, 컨테이너와 이미지 빌드는 항상 `--network host`로 실행한다.

### 4.2 빌드 이미지 (약 50분, 이미 있으면 생략)

```bash
$DK images | grep bigtop/slaves          # trunk-rockylinux-9 가 있으면 생략
cd /root/projects/bigtop
$DK build --network=host --rm -t bigtop/slaves:trunk-rockylinux-9 -f soop-build/Dockerfile.slaves . \
  > $B/logs/image-build.log 2>&1
```

`soop-build/Dockerfile.slaves`는 `docker/bigtop-slaves/Dockerfile.template`에서 Rocky 9용으로 생성해 둔 파일이다. `bigtop_toolchain`이 바뀌면 이미지를 다시 만든다. R 패키지 설치 단계에서 20분 넘게 로그가 멈춘 것처럼 보이는데 정상이다.

### 4.3 소스를 빌드용 복사본으로 동기화

`/root/projects/bigtop`에서 고친 내용을 `ws/bigtop`으로 보낸다. `build`, `output`, `dl`은 지우지 않도록 제외한다. `run-builds2.sh`도 함께 복사한다.

```bash
rsync -a --exclude build --exclude output --exclude dl --exclude .gradle --exclude .git /root/projects/bigtop/ $B/ws/bigtop/
cp /root/projects/bigtop/soop-build/run-builds2.sh $B/ws/run-builds2.sh
```

### 4.4 빌드 컨테이너

```bash
$DK ps --format '{{.Names}}' | grep bigtop-build || \
$DK run -d --network host --name bigtop-build \
  -v $B/ws:/ws -v $B/m2:/var/lib/jenkins/.m2 \
  bigtop/slaves:trunk-rockylinux-9 sleep infinity

$DK exec bigtop-build chown -R jenkins:jenkins /ws /var/lib/jenkins/.m2
```

동기화(4.3)를 한 뒤에는 `chown`을 다시 실행한다. 빌드는 `jenkins` 사용자로 돈다.

## 5. 빌드 실행

```bash
$DK exec -d -u jenkins -e HOME=/var/lib/jenkins bigtop-build \
  /ws/run-builds2.sh bigtop-utils bigtop-groovy bigtop-jsvc zookeeper hadoop hbase tez hive spark flink
```

`run-builds2.sh`는 인자로 받은 컴포넌트를 순서대로 `./gradlew <이름>-clean <이름>-rpm -PbuildThreads=16`으로 빌드하고, `/ws/logs/status.txt`에 시작·종료·종료 코드를 남긴다. 한 컴포넌트만 다시 돌릴 때는 그 이름만 넘긴다.

- 순서: Hadoop이 먼저, HBase와 Tez가 Hive보다 먼저여야 한다(Hive가 로컬 Maven 저장소의 산출물을 쓴다).
- 병렬: 서로 의존하지 않는 컴포넌트는 스크립트를 따로 한 번 더 실행해 동시에 돌려도 된다(실제로 Spark와 Flink, HBase와 Hive를 동시에 돌렸다). 같은 컴포넌트를 두 번 동시에 돌리면 안 된다.

### 소요 시간 (64코어 호스트, Maven 저장소가 비어 있을 때)

| 컴포넌트 | 시간 |
|---|---|
| Hadoop | 39분 |
| Spark | 1시간 40분 (Maven을 두 번 돈다) |
| Flink | 20분 |
| Hive | 16분 |
| HBase | 13분 |
| Tez | 3분 |
| ZooKeeper, bigtop-* | 각 2분 이하 |

## 6. 진행 확인

```bash
tail -f $B/ws/logs/status.txt
grep -E "^\[INFO\] Building .*\[[0-9]+/[0-9]+\]" $B/ws/logs/spark.log | tail -1   # Maven 모듈 진행
grep -cE "^\[ERROR\]" $B/ws/logs/hive.log
```

## 7. 결과 검증

```bash
cd $B/ws/logs
for c in bigtop-utils bigtop-groovy bigtop-jsvc zookeeper hadoop hbase tez hive spark flink; do
  printf "%-14s %s  rpms=%s\n" $c "$(grep -E '^BUILD (SUCCESSFUL|FAILED)' $c.log | tail -1)" \
    "$(find $B/ws/bigtop/output/$c -name '*.rpm' -not -name '*.src.rpm' | wc -l)"
done
```

2026-12-24 기준 정상 값: hadoop 32, spark 11, hive 9, hbase 7, zookeeper 6, flink 3, bigtop-jsvc 3, tez 1, bigtop-groovy 1, bigtop-utils 1.

## 8. Bigtop master 대비 수정 사항

`/root/projects/bigtop`의 브랜치 `soop-3.7-hadoop-3.5`에 들어 있다. `git diff master`로 확인한다.

| 파일 | 내용 | 이유 |
|---|---|---|
| `bigtop.bom` | Scala 2.13.17, HBase 2.6.7, Hive 4.1.0, Spark 4.1.4 | 버전 교체 |
| `{hive,tez,hbase,flink,spark}/do-component-build` | JDK 17 설정 블록 추가 | Hadoop 3.5.0 jar가 Java 17 바이트코드 |
| `hive/do-component-build` | `-Dguava.version=27.0-jre`, `-Dcurator.version=4.2.0` 제거 | Guava 27이 Hive 4.1.0의 ErrorProne과 충돌(오류 메시지 없이 `metastore-tools-common` 컴파일 실패), Curator는 Hive 기본값이 더 높음 |
| `spark/do-component-build` | `-Dkafka.version`, `-Dguava.version=27.0-jre` 제거 | Bigtop의 Kafka 4.4.0과 Guava 27은 Spark 4.1.4 기본값과 맞지 않음 |
| `hive/patch2-HIVE-28191.diff`, `patch3-HIVE-28986.diff` | 삭제 | Hive 4.1.0에 이미 반영됨 |
| `hive/patch2-jersey-client-for-hadoop-3.5.diff` | 추가 | Hadoop 3.5.0이 Jersey 1을 끌어오지 않음(hive-exec, WebHCat) |
| `hive/patch3-remove-unused-guice-cglib-import.diff` | 추가 | 쓰이지 않는 Guice 내부 클래스 import가 컴파일을 막음 |
| `hbase/patch1-revert-HBASE-28290.diff` | 2.6.7용으로 재생성 | 기존 패치가 2.6.7에 적용되지 않음 |
| `hbase/patch2-shaded-client-for-hadoop-3.5.diff` | 추가 | Hadoop 3.5.0의 Jersey 2 클래스가 셰이딩된 클라이언트 jar에 섞여 HBase 검사에 걸림 |

(경로는 모두 `bigtop-packages/src/common/` 기준)

## 9. 버전을 바꿀 때 확인할 것

1. 새 버전 소스를 받아 Bigtop 패치를 먼저 대조한다: `patch -p1 --dry-run < patchN-*.diff`. 이미 반영된 패치는 지우고, 안 맞는 패치는 다시 만든다.
2. 해당 버전 pom의 Hadoop 기본값과 Java 타깃을 확인한다. Hadoop 3.5.0에 링크되는 컴포넌트는 JDK 17 이상이어야 한다.
3. Spark를 바꾸면 그 Spark 마이너 버전용 Iceberg 런타임이 Maven Central에 실제로 있는지 확인한다(소스의 지원 목록이 아니라 jar 유무로 확인).
4. Maven이 오류 메시지 없이 `Compilation failure`만 내면, 해당 모듈의 `target/classes/javac.sh`를 직접 실행해 본다(포크된 javac의 예외가 Maven 로그에 안 찍힌다).
5. rpmbuild가 실패하면 소스가 `ws/bigtop/build/<컴포넌트>/rpm/BUILD`에 남는다. 거기서 `mvn -rf :<모듈>`로 실패 지점만 재현하면 빠르다.

## 10. 알려진 미해결 사항

- `spark-external` RPM이 비어 있다. `install_spark.sh`가 `external/`를 찾는데 Spark 소스는 `connector/`다.
- Spark RPM의 `LICENSE`, `licenses`가 3.5.8용 그대로다(`bigtop-packages/src/common/spark/LICENSE-binary`, `licenses-binary`).
- 빌드만 했고 설치·기동 시험은 하지 않았다.
- HBase 셰이딩 패치는 업스트림에 없는 자체 수정이다.

## 11. 정리 (필요할 때만)

```bash
$DK rm -f bigtop-build
kill $(cat $B/dockerd/dockerd.pid)     # 빌드 전용 dockerd만 종료
pkill -f "containerd --config $B/dockerd/containerd.toml"
```

## 12. EL8 (RHEL 8 호환) 빌드

2026-12-25에 실제로 성공한 절차다. 실제 RHEL 8 이미지는 구독이 필요해서 Rocky Linux 8.10에서 빌드한다. 4.1절의 빌드 전용 Docker와 `B`, `DK` 변수를 그대로 쓰고, 3절의 금지 사항도 똑같이 적용된다. Rocky 9 쪽 작업 디렉터리(`ws`)와 컨테이너(`bigtop-build`)는 건드리지 않는다.

### 12.1 Rocky 9 절차와 다른 점

| 항목 | Rocky 9 | EL8 |
|---|---|---|
| 이미지 | `bigtop/slaves:trunk-rockylinux-9` | `bigtop/slaves:trunk-rockylinux-8` |
| Dockerfile | `soop-build/Dockerfile.slaves` | `soop-build/Dockerfile.puppet-el8`, `soop-build/Dockerfile.slaves-el8` |
| 작업 디렉터리 | `$B/ws` | `$B/ws-el8` (컨테이너에는 똑같이 `/ws`로 마운트) |
| 컨테이너 | `bigtop-build` | `bigtop-build-el8` |
| Maven 저장소 | `$B/m2` | `$B/m2` 공유 (나중에 빌드한 쪽의 Hadoop 등 jar가 덮어쓴다) |
| RPM 태그 | `.el9` | `.el8` |

EL8에서만 필요한 것 두 가지가 `Dockerfile.slaves-el8`에 들어 있다.

| 문제 | 증상 | 해결 |
|---|---|---|
| 기본 GCC 8.5가 `std::filesystem`을 별도 라이브러리(libstdc++fs)로 둔다 | Hadoop `hadoop-hdfs-native-client`에서 `undefined reference to std::filesystem::...` | `gcc-toolset-9` 설치. `hadoop/do-component-build`가 EL8일 때만 `/opt/rh/gcc-toolset-9/enable`을 읽는다 |
| EPEL 8의 pandoc이 2.0.6이다 | Spark의 SparkR 단계에서 `pandoc version 2.8 or higher is required`, 이어서 `Vignette re-building failed` | pandoc 2.19.2 바이너리를 `/usr/local/bin/pandoc`으로 설치 |

### 12.2 빌드 이미지

Docker Hub에 Rocky 8용 puppet 이미지를 받아 쓰지 않고 둘 다 직접 만든다(puppet 약 3분, slaves 약 55분).

```bash
$DK images | grep rockylinux-8          # 둘 다 있으면 아래 "주의"만 확인하고 생략
cd /root/projects/bigtop
$DK build --network=host --rm -t bigtop/puppet:trunk-rockylinux-8 -f soop-build/Dockerfile.puppet-el8 . \
  > $B/logs/image-build-puppet-el8.log 2>&1
$DK build --network=host --rm -t bigtop/slaves:trunk-rockylinux-8 -f soop-build/Dockerfile.slaves-el8 . \
  > $B/logs/image-build-slaves-el8.log 2>&1
```

**주의:** 2026-12-25에 만든 `bigtop/slaves:trunk-rockylinux-8` 이미지에는 gcc-toolset-9와 pandoc 2.19.2가 들어 있지 않다. 그날은 돌고 있는 컨테이너 `bigtop-build-el8`에 직접 설치했고, `Dockerfile.slaves-el8`에는 그 뒤에 같은 내용을 적어 넣었다. 이 Dockerfile로 이미지를 다시 만들어 검증한 적은 없다. 그 이미지로 컨테이너를 새로 만들면 아래를 한 번 실행하거나 이미지를 다시 만든다.

```bash
$DK exec bigtop-build-el8 bash -c 'dnf -y install gcc-toolset-9-gcc gcc-toolset-9-gcc-c++ && cd /usr/src && \
  wget -q https://github.com/jgm/pandoc/releases/download/2.19.2/pandoc-2.19.2-linux-amd64.tar.gz && \
  tar -xzf pandoc-2.19.2-linux-amd64.tar.gz && rm -f pandoc-2.19.2-linux-amd64.tar.gz && \
  ln -sf /usr/src/pandoc-2.19.2/bin/pandoc /usr/local/bin/pandoc'
```

확인:

```bash
$DK exec bigtop-build-el8 bash -c 'ls /opt/rh/gcc-toolset-9/enable; pandoc --version | head -1'   # pandoc 2.19.2
```

### 12.3 소스 동기화와 컨테이너

```bash
W=$B/ws-el8
mkdir -p $W/bigtop $W/logs
rsync -a --exclude build --exclude output --exclude dl --exclude .gradle --exclude .git /root/projects/bigtop/ $W/bigtop/
cp /root/projects/bigtop/soop-build/run-builds2.sh $W/run-builds2.sh
[ -d $W/bigtop/dl ] || cp -a $B/ws/bigtop/dl $W/bigtop/dl     # 소스 tarball 재사용(없어도 빌드 때 받는다)

$DK ps --format '{{.Names}}' | grep bigtop-build-el8 || \
$DK run -d --network host --name bigtop-build-el8 \
  -v $W:/ws -v $B/m2:/var/lib/jenkins/.m2 \
  bigtop/slaves:trunk-rockylinux-8 sleep infinity

$DK exec bigtop-build-el8 chown -R jenkins:jenkins /ws
```

`jenkins`의 uid는 두 이미지 모두 2000이라 `m2`를 같이 써도 권한 문제가 없다. `m2`를 공유하므로 Rocky 9 빌드와 EL8 빌드를 동시에 돌리지 않는다.

### 12.4 빌드 실행

```bash
$DK exec -d -u jenkins -e HOME=/var/lib/jenkins bigtop-build-el8 \
  /ws/run-builds2.sh bigtop-utils bigtop-groovy bigtop-jsvc zookeeper hadoop hbase tez hive
# status.txt에 "END hadoop exit=0"이 찍힌 뒤에 따로 한 번 더 실행해 병렬로 돌린다
$DK exec -d -u jenkins -e HOME=/var/lib/jenkins bigtop-build-el8 /ws/run-builds2.sh spark flink
```

진행 확인과 검증은 6절, 7절과 같고 경로만 `$B/ws-el8`로 바꾼다. `.el8`이 아닌 RPM이 섞이지 않았는지도 본다.

```bash
tail -f $B/ws-el8/logs/status.txt
find $B/ws-el8/bigtop/output -name '*.rpm' -not -name '*.src.rpm' | grep -vc el8    # 0이어야 한다
```

2026-12-25 기준 정상 값은 Rocky 9과 같다: hadoop 32, spark 11, hive 9, hbase 7, zookeeper 6, flink 3, bigtop-jsvc 3, tez 1, bigtop-groovy 1, bigtop-utils 1 (합계 74).

소요 시간(Maven 저장소가 채워진 상태): Hadoop 39분, Spark 1시간 39분, Flink 20분, Hive 16분, HBase 13분, Tez 3분, 나머지 각 2분 이하.

### 12.5 EL8 미해결 사항

- Rocky 8 컨테이너 한 대에 Puppet으로 설치해 기동과 스모크 테스트까지 했다(2026-12-25). 실제 RHEL 8, 다중 노드, Kerberos, SparkR은 시험하지 않았다.
- PySpark는 EL8 기본 Python으로 동작하지 않는다. 13절의 수정이 들어 있다.
- `Dockerfile.slaves-el8`의 gcc-toolset-9, pandoc 단계는 이미지 재빌드로 검증하지 않았다(12.2).

### 12.6 정리 (필요할 때만)

```bash
$DK rm -f bigtop-build-el8
```

## 13. PySpark와 Python 버전 (EL8, EL9)

Spark 4.1의 PySpark는 Python 3.10 이상이 필요한데 `python3`가 EL8은 3.6, EL9은 3.9다. 그대로 두면 import 단계에서 실패한다.

| OS | 기본 `python3` | 증상 |
|---|---|---|
| EL8 | 3.6.8 | `ModuleNotFoundError: No module named 'importlib.resources'` |
| EL9 | 3.9 | `TypeError: unsupported operand type(s) for \|: 'type' and 'type'` |

두 배포판 모두 AppStream에 `python3.11`이 있어서 그것을 쓰도록 세 군데를 고쳤다(RHEL 계열 9 이하에만 적용).

| 파일 | 내용 |
|---|---|
| `bigtop-packages/src/rpm/spark/SPECS/spark.spec` | `spark-python`에 `Requires: python3.11` |
| `bigtop-packages/src/common/spark/spark-env.sh` | `PYSPARK_PYTHON`이 비어 있고 `python3`가 3.10 미만이며 `/usr/bin/python3.11`이 있으면 `PYSPARK_PYTHON=/usr/bin/python3.11` (`/etc/spark/conf.dist/spark-env.sh`로 패키징된다) |
| `bigtop-deploy/puppet/modules/spark/manifests/init.pp`, `templates/spark-env.sh` | `spark::python` 클래스가 `python3.11`을 설치하고 `spark-env.sh`에 `export PYSPARK_PYTHON=${PYSPARK_PYTHON:-python3.11}`을 넣는다. 실행기가 도는 `spark-yarn-slave` 노드에도 설치된다 |

다른 인터프리터를 쓰려면 hiera에서 바꾼다(`bigtop-deploy/puppet/hieradata/bigtop/cluster.yaml`에 주석으로 예시가 있다). 패키지 이름을 따로 주지 않으면 인터프리터 이름과 같은 패키지를 설치한다.

```yaml
spark::common::pyspark_python: "python3.12"
spark::common::pyspark_python_package: "python3.12"
```

작업 하나만 바꿀 때는 실행 환경에서 `PYSPARK_PYTHON`을 지정하면 된다. 이미 값이 있으면 위 설정은 건드리지 않는다.

확인(Spark가 설치된 노드에서):

```bash
rpm -q --requires spark-python | grep python3.11
grep PYSPARK_PYTHON /etc/spark/conf/spark-env.sh
cat > /tmp/p.py <<'EOF'
import sys
from pyspark.sql import SparkSession
spark = SparkSession.builder.getOrCreate()
print("PYRESULT", sys.version_info[:2], spark.range(100).selectExpr("sum(id)").first()[0])
spark.stop()
EOF
spark-submit --master yarn /tmp/p.py 2>/dev/null | grep PYRESULT     # PYRESULT (3, 11) 4950
```

검증 범위(2026-12-25, Rocky 8 노드 한 대): 새 저장소에서 `spark-python`을 설치하면 `python3.11`이 의존성으로 함께 설치됐고, Puppet 설정으로도, 패키지 기본 `spark-env.sh`만으로도 PySpark가 local과 YARN에서 Python 3.11로 동작했다.

남은 것:

- Rocky 9 쪽(`$B/ws/bigtop/output`)의 Spark RPM은 이 수정 뒤에 다시 빌드하지 않았다. EL9에 반영하려면 `spark`만 다시 빌드한다(5절). Puppet 수정도 EL9 노드에는 적용해 보지 않았다.
- Spark RPM의 버전·릴리스(`4.1.4-1`)를 올리지 않았으므로, 이전 빌드를 설치한 노드는 `dnf upgrade`로 바뀌지 않는다. `dnf reinstall spark-python` 또는 삭제 후 재설치가 필요하다.
