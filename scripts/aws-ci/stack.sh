#!/usr/bin/env bash
# Render only. The output is a CloudFormation template, with no credentials.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
jq -n --rawfile worker "$here/run.sh" '
def sub($text): {"Fn::Sub": $text};
def arn($path): sub("arn:${AWS::Partition}:"+$path);
def spec($lane):
  {version:0.2,env:{shell:"bash"},phases:{build:{commands:[
    ("set -euo pipefail\n" +
     "test \"$(git rev-parse HEAD)\" = \"$CODEBUILD_RESOLVED_SOURCE_VERSION\"\n" +
     "echo \"Testing $CODEBUILD_RESOLVED_SOURCE_VERSION\"\n" +
     "cat >/tmp/slopcore-ci.sh <<\u0027SLOP_WORKER\u0027\n" +
     $worker + "\nSLOP_WORKER\nbash /tmp/slopcore-ci.sh " + $lane)
  ]}}} | tojson;
def project($id;$lane):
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
                GitCloneDepth:1,ReportBuildStatus:false,BuildSpec:spec($lane)},
        Environment:{Type:"LINUX_CONTAINER",Image:"aws/codebuild/standard:8.0",
                     ComputeType:"BUILD_GENERAL1_MEDIUM",PrivilegedMode:false},
        LogsConfig:{CloudWatchLogs:{Status:"ENABLED",GroupName:{Ref:($id+"Logs")}}},
        ConcurrentBuildLimit:4,TimeoutInMinutes:30,QueuedTimeoutInMinutes:30
      }
    }
  };
{AWSTemplateFormatVersion:"2010-09-09",
 Description:"Slopcore on-demand CI. Only CloudWatch Logs permissions for build workers.",
 Resources:(project("Vector";"vector") + project("Rtl";"rtl"))}
'
