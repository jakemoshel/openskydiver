# Cloud planner setup

For the reference setup, select Vercel AI Gateway and enter `deepseek/deepseek-v4.1-flash`. Use the Gateway key for this route. Speech stays on the Mac with Parakeet MLX.

Open **Settings → Models**, choose a provider and model, and connect your account or save the API key. Review the disclosure and choose **Enable full-screen planning and review**. For ChatGPT, the app checks sign-in and the account model list through its dedicated Codex connection. For an API key, **Check status** offers a fixed prompt with a synthetic image. It may count toward usage. It includes no user task or screen data.

For a general or multi-step request, choose **Whole screen** in the command panel. Submit text or finish speaking. The provider can receive the request, a screenshot of the entire active display, relevant Accessibility labels, and explicit selected text. App-targeted captures stay local. Ordinary planning keeps raw speech on the Mac. Gemini Live has its own opt-in.

For follow-ups, the desktop app can include up to three related requests and short planner replies from this session with the same provider and model. This context expires after 90 seconds of inactivity. A new topic or explicit stop clears it. Prior actions do not grant permission to send, delete, or repeat anything. Ignored conversation, local dictation, earlier screenshots and Accessibility snapshots are excluded from this context.

In a noisy room, use **Settings → Voice → Require wake phrase** or Hold to Talk. The hands-free filter uses the words it hears. It cannot identify who spoke or recover a command drowned out by another speaker.

Stop, exact single commands, and literal dictation remain available locally. Engine can prepare the session while you speak. A partial transcript never starts a cloud plan. If the provider is unavailable, address the reported issue and submit the request again explicitly. Check the app before repeating a request that may already have acted.

To withdraw consent, choose **Turn off planner** in **Settings → Models**. The managed brain closes the session to stop new calls and cancel active work where possible. Revoking consent cannot recall transmitted data. Changing the provider or model requires fresh approval. With a saved Vercel AI Gateway key, choosing a model in the picker approves and checks that choice in one step.

When the planner reports completion, the Mac takes one fresh screenshot of the entire active display and sends it to the same provider for a final visual review. It reports completion only on confirmation. Uncertain, contradicted, interrupted, or unavailable reviews end the task without further actions. Existing planner consent must be renewed to include the final image.
