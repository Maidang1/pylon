# Amazon Bedrock

Select `bedrock` or its `bedrock-converse-stream` alias and pass the model or inference profile ID for your region. Supply credentials to the daemon before starting it.

```sh
export AWS_REGION=us-west-2
pylon-agent --provider bedrock --model us.anthropic.claude-sonnet-4-6
```

Pylon uses a configured API key or `AWS_BEARER_TOKEN_BEDROCK` as a [Bedrock bearer token](https://docs.aws.amazon.com/bedrock/latest/userguide/api-keys-use.html). With no bearer token it can [sign requests](bedrock-auth.md) with `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` and an optional `AWS_SESSION_TOKEN`. The region comes from `AWS_REGION`, then `AWS_DEFAULT_REGION`, then `us-east-1`. Restart the daemon after changing credentials. `AWS_ENDPOINT_URL_BEDROCK_RUNTIME` selects a custom trusted endpoint. Editing the URL in API Config does not give an arbitrary new endpoint access to ambient signing credentials.

The [ConverseStream API](https://docs.aws.amazon.com/bedrock/latest/APIReference/API_runtime_ConverseStream.html) receives the system instructions, ordered conversation, image blocks and Python tool schema. A tool response carries the same tool-use ID. The binary stream decoder verifies frame checksums, streams text and reasoning, reconstructs split JSON arguments and discards partial calls on truncation or errors. Signed reasoning follows the issuing endpoint and model. Pylon records cache reads and writes separately and includes them in total input. Costs without a configured price remain unknown.

A specific model can reject image, structured-output or thinking settings. Hosted web search is unavailable through this adapter. Use a configured search service through the kernel. Playback and failure tests in [bedrock.test.ts](../tests/bedrock.test.ts) use loopback providers and invented credentials. They do not exercise live account entitlements.

The upstream reference is [Prime's Bedrock provider at 35ca7fa](https://github.com/PrimeIntellect-ai/prime-agent/tree/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-ai/src/providers/bedrock).
