#!/usr/bin/env bash
# Render only. The output is a CloudFormation template, with no credentials.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
jq -n --rawfile worker "$here/run.sh" --rawfile suites "$here/suites.sh" '
def sub($text): {"Fn::Sub": $text};
def arn($path): sub("arn:${AWS::Partition}:"+$path);
def spec:
  {version:0.2,env:{shell:"bash"},phases:{build:{commands:[
    ("set -euo pipefail\n" +
     "test \"$(git rev-parse HEAD)\" = \"$CODEBUILD_RESOLVED_SOURCE_VERSION\"\n" +
     "echo \"Testing $CODEBUILD_RESOLVED_SOURCE_VERSION\"\n" +
     "cat >/tmp/slopcore-ci.sh <<\u0027SLOP_WORKER\u0027\n" +
     $worker + "\nSLOP_WORKER\n" +
     "cat >/tmp/slopcore-suites.sh <<\u0027SLOP_SUITES\u0027\n" +
     $suites + "\nSLOP_SUITES\n" +
     "case \"$CI_SUITE\" in\n" +
     " rtl|vector) bash /tmp/slopcore-ci.sh \"$CI_SUITE\" ;;\n" +
     " scalar) bash /tmp/slopcore-ci.sh scalar \"$CI_VECTOR\" ;;\n" +
     " *) bash /tmp/slopcore-suites.sh \"$CI_SUITE\" \"$CI_VECTOR\" ;;\n" +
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
        Environment:{Type:"LINUX_CONTAINER",Image:"aws/codebuild/standard:8.0",
                     ComputeType:"BUILD_GENERAL1_MEDIUM",PrivilegedMode:false,
                     EnvironmentVariables:[{Name:"CI_SUITE",Value:$lane},{Name:"CI_VECTOR",Value:"0"}]},
        LogsConfig:{CloudWatchLogs:{Status:"ENABLED",GroupName:{Ref:($id+"Logs")}}},
        ConcurrentBuildLimit:4,TimeoutInMinutes:$minutes,QueuedTimeoutInMinutes:30
      }
    }
  };
{AWSTemplateFormatVersion:"2010-09-09",
 Description:"Slopcore on-demand CI. Only CloudWatch Logs permissions for build workers.",
 Mappings:{Embedded:{Scripts:{Build:spec}}},
 Resources:(project("Vector";"vector";30) + project("Rtl";"rtl";30) +
            project("Scalar";"scalar";55) + project("Unit";"unit";45) +
            project("Reference";"reference";75) + project("Sdk";"sdk";45) +
            project("Crypto";"crypto";60))}
'
