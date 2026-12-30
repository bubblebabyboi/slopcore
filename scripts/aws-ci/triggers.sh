#!/usr/bin/env bash
# Render the private AWS trigger stack. Once deployed, keep the first
# installation time on every update so older runs will never be replayed.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
jq -n --rawfile dispatch "$here/dispatch.js" '
def sub($text): {"Fn::Sub": $text};
def attr($name): {"Fn::GetAtt":[$name,"Arn"]};
def project($lane): sub("arn:${AWS::Partition}:codebuild:${AWS::Region}:${AWS::AccountId}:project/slopcore-ci-"+$lane);
{AWSTemplateFormatVersion:"2010-09-09",Description:"Slopcore manual and nightly build requests",
 Parameters:{Since:{Type:"String",Description:"UTC time this integration first became active"}},
 Resources:{
  Ledger:{Type:"AWS::DynamoDB::Table",Properties:{
    BillingMode:"PAY_PER_REQUEST",AttributeDefinitions:[{AttributeName:"id",AttributeType:"S"}],
    KeySchema:[{AttributeName:"id",KeyType:"HASH"}],
    TimeToLiveSpecification:{AttributeName:"expires",Enabled:true}
  }},
  Logs:{Type:"AWS::Logs::LogGroup",Properties:{
    LogGroupName:"/aws/lambda/slopcore-ci-trigger",RetentionInDays:14
  }},
  Role:{Type:"AWS::IAM::Role",Properties:{
    AssumeRolePolicyDocument:{Version:"2012-10-17",Statement:[{
      Effect:"Allow",Principal:{Service:"lambda.amazonaws.com"},Action:"sts:AssumeRole"
    }]},
    Policies:[{PolicyName:"Dispatch",PolicyDocument:{Version:"2012-10-17",Statement:[
      {Effect:"Allow",Action:"codebuild:StartBuild",Resource:(
        ["rtl","vector","scalar","unit","reference","sdk","crypto","soc","directed","act","linux",
         "clean","formal","compliance","spike","debian","evidence"]|map(project(.)))},
      {Effect:"Allow",Action:["dynamodb:GetItem","dynamodb:PutItem"],Resource:attr("Ledger")},
      {Effect:"Allow",Action:["logs:CreateLogStream","logs:PutLogEvents"],Resource:attr("Logs")}
    ]}}]
  }},
  Poller:{Type:"AWS::Lambda::Function",Properties:{
    FunctionName:"slopcore-ci-trigger",Runtime:"nodejs22.x",Handler:"index.handler",
    Code:{ZipFile:$dispatch},Role:attr("Role"),Timeout:120,MemorySize:256,
    ReservedConcurrentExecutions:1,Environment:{Variables:{LEDGER:{Ref:"Ledger"},SINCE:{Ref:"Since"}}}
  }},
  Timer:{Type:"AWS::Events::Rule",Properties:{
    State:"ENABLED",ScheduleExpression:"rate(3 minutes)",
    Targets:[{Arn:attr("Poller"),Id:"dispatch",RetryPolicy:{MaximumRetryAttempts:1,MaximumEventAgeInSeconds:180}}]
  }},
  Invoke:{Type:"AWS::Lambda::Permission",Properties:{
    Action:"lambda:InvokeFunction",Principal:"events.amazonaws.com",
    FunctionName:{Ref:"Poller"},SourceArn:attr("Timer")
  }}
 }}
'
