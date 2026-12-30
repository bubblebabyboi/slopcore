#!/usr/bin/env bash
# Render the isolated GitHub status writer. The credential value is
# provisioned separately through Secrets Manager, never CloudFormation.
set -euo pipefail
jq -n '
def attr($name): {"Fn::GetAtt":[$name,"Arn"]};
{AWSTemplateFormatVersion:"2010-09-09",
 Description:"Publish AWS PR checks on Slopcore test merge commits",
 Parameters:{Bucket:{Type:"String"},Digest:{Type:"String",AllowedPattern:"[a-f0-9]{64}"}},
 Resources:{
  Credential:{Type:"AWS::SecretsManager::Secret",DeletionPolicy:"Retain",UpdateReplacePolicy:"Retain",
    Properties:{Name:"slopcore/ci/reporter",Description:"GitHub PR status writer for Slopcore"}},
  Logs:{Type:"AWS::Logs::LogGroup",Properties:{
    LogGroupName:"/aws/lambda/slopcore-ci-reporter",RetentionInDays:14}},
  Role:{Type:"AWS::IAM::Role",Properties:{
    AssumeRolePolicyDocument:{Version:"2012-10-17",Statement:[{
      Effect:"Allow",Principal:{Service:"lambda.amazonaws.com"},Action:"sts:AssumeRole"
    }]},
    Policies:[{PolicyName:"ReadAndPost",PolicyDocument:{Version:"2012-10-17",Statement:[
      {Effect:"Allow",Action:"secretsmanager:GetSecretValue",Resource:{Ref:"Credential"}},
      {Effect:"Allow",Action:"dynamodb:GetItem",Resource:{"Fn::Sub":
        "arn:${AWS::Partition}:dynamodb:${AWS::Region}:${AWS::AccountId}:table/slopcore-ci-pr-results"}},
      {Effect:"Allow",Action:["logs:CreateLogStream","logs:PutLogEvents"],Resource:attr("Logs")}
    ]}}]
  }},
  RestrictedReader:{Type:"AWS::SecretsManager::ResourcePolicy",Properties:{
    SecretId:{Ref:"Credential"},BlockPublicPolicy:true,
    ResourcePolicy:{Version:"2012-10-17",Statement:[{
      Effect:"Deny",Principal:"*",Action:"secretsmanager:GetSecretValue",Resource:"*",
      Condition:{ArnNotEquals:{"aws:PrincipalArn":attr("Role")}}
    }]}
  }},
  Reporter:{Type:"AWS::Lambda::Function",DependsOn:"RestrictedReader",Properties:{
    FunctionName:"slopcore-ci-reporter",Runtime:"provided.al2023",Handler:"bootstrap",
    Code:{S3Bucket:{Ref:"Bucket"},S3Key:{"Fn::Sub":"private/${Digest}.zip"}},
    Role:attr("Role"),Timeout:100,MemorySize:256,
    ReservedConcurrentExecutions:1,Environment:{Variables:{CREDENTIAL:{Ref:"Credential"}}}
  }},
  Timer:{Type:"AWS::Events::Rule",Properties:{
    State:"ENABLED",ScheduleExpression:"rate(2 minutes)",
    Targets:[{Arn:attr("Reporter"),Id:"post",RetryPolicy:{MaximumRetryAttempts:1,MaximumEventAgeInSeconds:120}}]
  }},
  Invoke:{Type:"AWS::Lambda::Permission",Properties:{
    Action:"lambda:InvokeFunction",Principal:"events.amazonaws.com",
    FunctionName:{Ref:"Reporter"},SourceArn:attr("Timer")
  }}
 }}
'
