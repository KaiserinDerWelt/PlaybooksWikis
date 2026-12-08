using System.ClientModel;
using Azure.AI.OpenAI;
using Microsoft.Extensions.Options;
using OpenAI.Chat;

namespace PlaybookAgent;

/// <summary>A message in the agent's conversation with the model.</summary>
public sealed record AgentMessage(string Role, string? Content, IReadOnlyList<ToolCall>? ToolCalls = null, string? ToolCallId = null)
{
    public static AgentMessage System(string text) => new("system", text);
    public static AgentMessage User(string text) => new("user", text);
    public static AgentMessage Assistant(IReadOnlyList<ToolCall> calls) => new("assistant", null, calls);
    public static AgentMessage Tool(string callId, string text) => new("tool", text, null, callId);
}

public sealed record ToolCall(string Id, string Name, string ArgumentsJson);

public sealed record ToolDefinition(string Name, string Description, string ParametersJsonSchema);

/// <summary>One model response: either tool calls, or the final answer as JSON text.</summary>
public sealed record ModelTurn(IReadOnlyList<ToolCall> ToolCalls, string? Content, int InputTokens, int OutputTokens);

/// <summary>Chat model abstraction, so the agent loop and its guardrails can be tested without Azure.</summary>
public interface IChatModel
{
    Task<ModelTurn> CompleteAsync(IReadOnlyList<AgentMessage> messages, IReadOnlyList<ToolDefinition> tools,
        string finalAnswerJsonSchema, CancellationToken cancellationToken);
}

/// <summary>Azure OpenAI chat deployment, called with the app's managed identity.</summary>
public sealed class AzureOpenAIChatModel(AzureOpenAIClient client, IOptions<AgentOptions> options) : IChatModel
{
    private readonly ChatClient _chat = client.GetChatClient(options.Value.ChatDeployment);

    public async Task<ModelTurn> CompleteAsync(IReadOnlyList<AgentMessage> messages, IReadOnlyList<ToolDefinition> tools,
        string finalAnswerJsonSchema, CancellationToken cancellationToken)
    {
        var chatOptions = new ChatCompletionOptions
        {
            Temperature = 0f,
            ResponseFormat = ChatResponseFormat.CreateJsonSchemaFormat("agent_answer", BinaryData.FromString(finalAnswerJsonSchema), jsonSchemaIsStrict: true),
        };
        foreach (var tool in tools)
        {
            chatOptions.Tools.Add(ChatTool.CreateFunctionTool(tool.Name, tool.Description, BinaryData.FromString(tool.ParametersJsonSchema)));
        }

        ClientResult<ChatCompletion> result = await _chat.CompleteChatAsync(messages.Select(ToChatMessage), chatOptions, cancellationToken);
        ChatCompletion completion = result.Value;
        var calls = completion.ToolCalls.Select(c => new ToolCall(c.Id, c.FunctionName, c.FunctionArguments.ToString())).ToList();
        string? content = completion.Content.Count > 0 ? string.Concat(completion.Content.Select(p => p.Text)) : null;
        return new ModelTurn(calls, content, completion.Usage?.InputTokenCount ?? 0, completion.Usage?.OutputTokenCount ?? 0);
    }

    private static ChatMessage ToChatMessage(AgentMessage m) => m.Role switch
    {
        "system" => new SystemChatMessage(m.Content),
        "user" => new UserChatMessage(m.Content),
        "assistant" => new AssistantChatMessage(m.ToolCalls!.Select(c =>
            ChatToolCall.CreateFunctionToolCall(c.Id, c.Name, BinaryData.FromString(c.ArgumentsJson)))),
        "tool" => new ToolChatMessage(m.ToolCallId, m.Content),
        _ => throw new ArgumentOutOfRangeException(nameof(m), m.Role, "Unknown role."),
    };
}
