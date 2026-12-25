# Licensed to the Apache Software Foundation (ASF) under one or more
# contributor license agreements.  See the NOTICE file distributed with
# this work for additional information regarding copyright ownership.
# The ASF licenses this file to You under the Apache License, Version 2.0
# (the "License"); you may not use this file except in compliance with
# the License.  You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

class spark {

  class deploy ($roles) {
    if ('spark-client' in $roles) {
      include spark::client
    }

    if ('spark-on-yarn' in $roles) {
      include spark::yarn
    }

    if ('spark-yarn-slave' in $roles) {
      include spark::yarn_slave
    }

    if ('spark-master' in $roles) {
      include spark::master
    }

    if ('spark-worker' in $roles) {
      include spark::worker
    }

    if ('spark-history-server' in $roles) {
      include spark::history_server
    }

    if ('spark-thriftserver' in $roles) {
      include spark::spark_thriftserver
    }
    
  }

  class spark_thriftserver {
    include spark::common

    package { 'spark-thriftserver': 
      ensure => latest,
    }

    service { 'spark-thriftserver':
      ensure     => running,
      subscribe  => [
        Package['spark-thriftserver'],
        File['/etc/spark/conf/spark-env.sh'],
        File['/etc/spark/conf/spark-defaults.conf'],
      ],
      hasrestart => true,
      hasstatus  => true,
    }

    Exec<| title == "init hdfs" |> -> Service["spark-thriftserver"]
  }

  class client {
    include spark::common
    include spark::sparkr

    package { 'spark-python':
      ensure  => latest,
      require => Package['spark-core'],
    }

    package { 'spark-external':
      ensure  => latest,
      require => Package['spark-core'],
    }
  }

  class master {
    include spark::common

    package { "spark-master":
      ensure => latest,
    }

    service { 'spark-master':
      ensure     => running,
      subscribe  => [
        Package['spark-master'],
        File['/etc/spark/conf/spark-env.sh'],
        File['/etc/spark/conf/spark-defaults.conf'],
      ],
      hasrestart => true,
      hasstatus  => true,
    }
  }

  class worker {
    include spark::common

    package { "spark-worker":
      ensure => latest,
    }

    service { 'spark-worker':
      ensure     => running,
      subscribe  => [
        Package['spark-worker'],
        File['/etc/spark/conf/spark-env.sh'],
        File['/etc/spark/conf/spark-defaults.conf'],
      ],
      hasrestart => true,
      hasstatus  => true,
    }
  }

  class history_server {
    include spark::common

    package { 'spark-history-server':
      ensure => latest,
    }

    service { 'spark-history-server':
      ensure     => running,
      subscribe  => [
        Package['spark-history-server'],
        File['/etc/spark/conf/spark-env.sh'],
        File['/etc/spark/conf/spark-defaults.conf'],
      ],
      hasrestart => true,
      hasstatus => true,
    }
  }

  class yarn {
    include spark::common
    include spark::datanucleus
  }

  class yarn_slave {
    include spark::yarn_shuffle
    include spark::python
    include spark::datanucleus
  }

  class yarn_shuffle {
    package { 'spark-yarn-shuffle':
      ensure => latest,
    }
  }

  # PySpark needs Python 3.10 or later on the client and on every node that runs
  # executors. python3 is 3.6 on EL8 and 3.9 on EL9, so python3.11 is used there.
  # spark::common::pyspark_python overrides the interpreter (PYSPARK_PYTHON) and
  # spark::common::pyspark_python_package the package that provides it.
  class python {
    $el_with_old_python = ($operatingsystem =~ /(?i:(centos|redhat|rocky|almalinux|oraclelinux))/
      and versioncmp($operatingsystemmajrelease, '9') <= 0)
    $default_interpreter = $el_with_old_python ? {
      true    => 'python3.11',
      default => false,
    }
    $interpreter = hiera('spark::common::pyspark_python', $default_interpreter)
    $package = hiera('spark::common::pyspark_python_package', $interpreter)

    if ($package) {
      package { $package:
        ensure => installed,
      }
    }
  }

  class datanucleus {
    package { 'spark-datanucleus':
      ensure => latest,
    }
  }

  class sparkr {
    if ($operatingsystem == 'openEuler') {
      $rurl = "https://cran.r-project.org/src/base/R-4/"
      $rfile = "R-4.4.3.tar.gz"
      $rdir = "R-4.4.3"

      $pkgs = [
        "bzip2-devel",
        "gcc-c++",
        "gcc-gfortran",
        "libcurl-devel",
        "perl-Digest-SHA",
        "pcre-devel",
        "readline-devel",
        "xz-devel",
      ]
      package { $pkgs:
        ensure => installed,
        before => [Exec["install_R"]],
      }

      exec { "download_R":
        cwd  => "/usr/src",
        command => "/usr/bin/wget $rurl/$rfile && mkdir -p $rdir && /bin/tar -xvzf $rfile -C $rdir --strip-components=1 && cd $rdir",
        creates => "/usr/src/$rdir",
      }
      exec { "install_R":
        cwd => "/usr/src/$rdir",
        command => "/usr/src/$rdir/configure --with-recommended-packages=yes --without-x --with-cairo --with-libpng --with-libtiff --with-jpeglib --with-tcltk --with-blas --with-lapack --enable-R-shlib --prefix=/usr/local && /usr/bin/make && /usr/bin/make install && /sbin/ldconfig",
        creates => "/usr/local/bin/R",
        require => [Exec["download_R"]],
        before  => [Package["spark-sparkr"]],
        timeout => 3000
      }
    }

    package { 'spark-sparkr':
      ensure => latest,
    }
  }

  class common(
      $spark_thrift_server_without_hive = true,
      $spark_hadoop_javax_jdo_option_ConnectionURL = undef,
      $spark_hadoop_javax_jdo_option_ConnectionDriverName = undef,
      $spark_hive_server2_thrift_port = undef,
      $spark_sql_warehouse_dir = undef,
      $hive_metastore_version = undef,
      $hive_metastore_jars_path = undef,
      $master_url = undef,
      $master_host = $fqdn,
      $zookeeper_connection_string = undef,
      $master_port = 7077,
      $worker_port = 7078,
      $master_ui_port = 8080,
      $worker_ui_port = 8081,
      $history_ui_port = 18080,
      $use_yarn_shuffle_service = false,
      $event_log_dir =  "hdfs:///var/log/spark/apps",
      $history_log_dir = "hdfs:///var/log/spark/apps",
      $extra_lib_dirs = "/usr/lib/hadoop/lib/native",
      $driver_mem = "1g",
      $executor_mem = "1g",
  ) {

### This is an ungodly hack to deal with the consequence of adding
### unconditional hive-support into Spark
### The addition is tracked by BIGTOP-2154
### The real fix will come in BIGTOP-2268
    include spark::datanucleus
    include spark::python
    $pyspark_python = $spark::python::interpreter

    package { 'spark-core':
      ensure => latest,
    }

    # The templates point Spark at the standalone master only when the standalone
    # roles are deployed on this node, and at YARN otherwise. The roles belong to
    # spark::deploy, so they are not visible to the templates as @roles.
    $deploy_roles = getvar('spark::deploy::roles')
    $standalone = $deploy_roles ? {
      Array   => !empty(intersection($deploy_roles, ['spark-master', 'spark-worker'])),
      default => false,
    }

    if $zookeeper_connection_string == undef {
      $spark_daemon_java_opts = "\"-Dspark.deploy.recoveryMode=NONE\""
    } else {
      $spark_daemon_java_opts = "\"-Dspark.deploy.recoveryMode=ZOOKEEPER -Dspark.deploy.zookeeper.url=${zookeeper_connection_string}\""
    }

    file { '/etc/spark/conf/spark-env.sh':
      content => template('spark/spark-env.sh'),
      require => Package['spark-core'],
    }

    file { '/etc/spark/conf/spark-defaults.conf':
      content => template('spark/spark-defaults.conf'),
      require => Package['spark-core'],
    }

    file { '/etc/spark/conf/log4j2.properties':
      source  => '/etc/spark/conf/log4j2.properties.template',
      require => Package['spark-core'],
    }
  }
}
