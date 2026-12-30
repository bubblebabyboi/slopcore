#!/usr/bin/env bash
# Render only. The output is a CloudFormation template, with no credentials.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
group=${1:-core}
[[ $group == core || $group == extra ]] || { echo "usage: $0 [core|extra]" >&2; exit 2; }
# Keep the CloudFormation request below 51,200 bytes and pin the worker
# scripts at deployment time. The build never executes a worker from a PR.
pack() { gzip -9nc <"$here/$1.sh" | base64 | tr -d '\n'; }
jq -cn --arg group "$group" --arg worker "$(pack run)" --arg suites "$(pack suites)" \
  --arg formal "$(pack formal)" --arg spike "$(pack spike)" --arg debian "$(pack debian)" \
  --arg clean "$(pack clean)" --arg compliance "$(pack compliance)" --arg evidence "$(pack evidence)" \
  --arg soc "$(pack soc)" --arg directed "$(pack directed)" --arg act "$(pack act)" \
  --arg linux "$(pack linux)" '
def sub($text): {"Fn::Sub": $text};
def arn($path): sub("arn:${AWS::Partition}:"+$path);
def install($name;$script):
  if ($script|length) == 0 then error("missing worker "+$name)
  else "echo "+$script+" | base64 -d | gzip -d > /tmp/slopcore-"+$name+".sh\n" end;
def spec:
  {version:0.2,env:{shell:"bash"},phases:{build:{commands:[
    ("set -euo pipefail\n" +
     "test \"$(git rev-parse HEAD)\" = \"$CODEBUILD_RESOLVED_SOURCE_VERSION\"\n" +
     "echo \"Testing $CODEBUILD_RESOLVED_SOURCE_VERSION\"\n" +
     install("ci";$worker) + install("suites";$suites) +
     install("soc";$soc) + install("directed";$directed) + install("act";$act) +
     install("linux";$linux) +
     "case \"$CI_SUITE\" in\n" +
     " rtl|vector) bash /tmp/slopcore-ci.sh \"$CI_SUITE\" ;;\n" +
     " scalar) bash /tmp/slopcore-ci.sh scalar \"$CI_VECTOR\" ;;\n" +
     " soc|directed) bash \"/tmp/slopcore-$CI_SUITE.sh\" \"$CI_VECTOR\" ;;\n" +
     " act) bash /tmp/slopcore-act.sh \"$CI_VECTOR\" \"${CI_SHARD:-smoke}\" ;;\n" +
     " linux) bash /tmp/slopcore-linux.sh \"$CI_VECTOR\" \"$CI_CORE\" ;;\n" +
     " *) bash /tmp/slopcore-suites.sh \"$CI_SUITE\" \"$CI_VECTOR\" ;;\n" +
     "esac")
  ]}}} | tojson;
def extra:
  {version:0.2,env:{shell:"bash"},phases:{build:{commands:[
    ("set -euo pipefail\n" +
     "if [[ $CI_SUITE == clean ]]; then\n" +
     "  apt-get -o Acquire::Retries=3 update -qq\n" +
     "  DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Retries=3 install -y -qq git ca-certificates sudo\n" +
     "fi\n" +
     "test \"$(git rev-parse HEAD)\" = \"$CODEBUILD_RESOLVED_SOURCE_VERSION\"\n" +
     "echo \"Testing $CODEBUILD_RESOLVED_SOURCE_VERSION\"\n" +
     install("ci";$worker) + install("act";$act) + install("formal";$formal) +
     install("clean";$clean) + install("compliance";$compliance) +
     install("debian";$debian) + install("spike";$spike) + install("evidence";$evidence) +
     "case \"$CI_SUITE\" in\n" +
     " clean|formal|compliance|evidence) bash \"/tmp/slopcore-$CI_SUITE.sh\" ;;\n" +
     " debian) if [[ $CI_VECTOR == both ]]; then\n" +
     "   rc=0; for v in 0 1; do bash /tmp/slopcore-debian.sh \"$v\" || rc=1; done; exit $rc\n" +
     "   else bash /tmp/slopcore-debian.sh \"$CI_VECTOR\"; fi ;;\n" +
     " spike) bash /tmp/slopcore-spike.sh \"$CI_VECTOR\" \"$CI_CORE\" ;;\n" +
     " *) exit 2 ;;\n" +
     "esac")
  ]}}} | tojson;
def project($id;$lane;$minutes):
  ("slopcore-ci-"+$lane) as $name |
  ("/aws/codebuild/"+$name) as $logs |
  {
    ($id+"Logs"):{
      Type:"AWS::Logs::LogGroup",
      Properties:{LogGroupName:$logs,RetentionInDays:14}
    },
    ($id+"Role"):{
      Type:"AWS::IAM::Role",
      Properties:{
        AssumeRolePolicyDocument:{Version:"2012-10-17",Statement:[{
          Effect:"Allow",Principal:{Service:"codebuild.amazonaws.com"},
          Action:"sts:AssumeRole",
          Condition:{StringEquals:{
            "aws:SourceAccount":{Ref:"AWS::AccountId"},
            "aws:SourceArn":arn("codebuild:${AWS::Region}:${AWS::AccountId}:project/"+$name)
          }}
        }]},
        Policies:[{PolicyName:"OwnBuildLogs",PolicyDocument:{
          Version:"2012-10-17",Statement:[{
            Effect:"Allow",Action:["logs:CreateLogStream","logs:PutLogEvents"],
            Resource:arn("logs:${AWS::Region}:${AWS::AccountId}:log-group:"+$logs+":log-stream:*")
          }]
        }}]
      }
    },
    ($id+"Build"):{
      Type:"AWS::CodeBuild::Project",
      Properties:{
        Name:$name,Description:("Slopcore "+$lane+" checks, no deployment access"),BadgeEnabled:true,
        ServiceRole:{"Fn::GetAtt":[($id+"Role"),"Arn"]},
        Artifacts:{Type:"NO_ARTIFACTS"},Cache:{Type:"NO_CACHE"},
        Source:{Type:"GITHUB",Location:"https://github.com/bubblebabyboi/slopcore.git",
                GitCloneDepth:1,ReportBuildStatus:false,
                BuildSpec:{"Fn::FindInMap":["Embedded","Scripts","Build"]}},
        Environment:{Type:"LINUX_CONTAINER",
                     Image:(if $lane == "clean" then "public.ecr.aws/ubuntu/ubuntu:24.04" else "aws/codebuild/standard:8.0" end),
                     ComputeType:"BUILD_GENERAL1_MEDIUM",PrivilegedMode:false,
                     EnvironmentVariables:[{Name:"CI_SUITE",Value:$lane},
                        {Name:"CI_VECTOR",Value:(if $lane == "debian" then "both" else "0" end)}]},
        LogsConfig:{CloudWatchLogs:{Status:"ENABLED",GroupName:{Ref:($id+"Logs")}}},
        ConcurrentBuildLimit:(if $lane == "linux" then 8 elif $lane == "act" then 9
                              elif $lane == "spike" then 6 else 4 end),
        TimeoutInMinutes:$minutes,QueuedTimeoutInMinutes:30
      }
    }
  };
{AWSTemplateFormatVersion:"2010-09-09",
 Description:"Slopcore on-demand CI. Only CloudWatch Logs permissions for build workers.",
 Mappings:{Embedded:{Scripts:{Build:(if $group == "extra" then extra else spec end)}}},
 Resources:(if $group == "extra" then
            project("Clean";"clean";40) + project("Formal";"formal";90) +
            project("Debian";"debian";90) + project("Compliance";"compliance";90) +
            project("Spike";"spike";150) + project("Evidence";"evidence";10)
            else project("Vector";"vector";30) + project("Rtl";"rtl";30) +
            project("Scalar";"scalar";90) + project("Unit";"unit";45) +
            project("Reference";"reference";75) + project("Sdk";"sdk";45) +
            project("Crypto";"crypto";60) + project("Soc";"soc";90) +
            project("Directed";"directed";150) + project("Act";"act";150) +
            project("Linux";"linux";110) end)}
'
