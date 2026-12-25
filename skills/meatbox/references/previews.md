# Preview a visible UI change

Before asking for approval of a visible UI change, call `context`. The account setting
`showRealAfterPreviews` decides which images the card carries.

## On: show a real After

1. Draft only the visible part of the change in the app's own code, in a throwaway checkout.
   Every value shown must be what the real code would show.
2. Capture After with the same method and data as Before.
3. Send both images in `comparisons` and name the model that drafted the change in `changes`:

   ```json
   {"comparisons":[{"name":"Phone","before":"phone-weekly.png","after":"phone-daily.png","changes":"Daily labels expose the June 4 outage. Drafted by example-model."}]}
   ```

4. Keep the draft until the card is settled. Never give its code to whoever builds the change.

The person can mark the pair and send the marks back. Draft and capture the redraw the same way, then
[answer the marks](delivery.md#answer-marks). Until the card is answered, cancelled or expired, keep:

- the draft checkout and its thread
- one saved patch and the image files for each version, named by the digest of its After
- the capture script

Keep the app that you capture running for about 30 minutes after the last redraw, then stop it. Start
it again if more marks arrive. Once the card is settled, remove the checkout, branch, patches, images
and script.

When a scene moves, freeze it. Use the same traffic, people, seed and time in Before and in every
After, so that only the change differs.

See the [before and after example](examples/create/before_after.json).

### Make the draft in T3 Code

Start a thread for the draft. Leave out `--model` and `--provider` so that T3's default model runs.

```sh
t3 thread start . "<brief>" --worktree <base-commit> --branch <throwaway-branch> --wait --json
t3 thread configure <thread-id> --json
t3 thread settle <thread-id>
```

`--wait` can take several minutes, so allow for that in the command timeout. It exits 0 when the
draft is done, 1 when the run failed and 2 when it waits for an answer. `configure` prints the model
that ran. Send each redraw to the same thread. When the draft failed or the card is settled, settle
the thread and remove its worktree and branch.

Without T3 Code, or when T3 has no default model, make the draft yourself. If the model is off,
signed out or out of quota, do not switch to another account, provider or model. Use the pinned
Before instead.

## Off, or no draft possible: pin the Before

Draw numbered pins on the Before image where the change goes. Attach it once in
`evidence.attachments`, not as a `comparisons` pair, and leave out `requiresFullCoverage`. List what
changes at each number in `presentation.context`. If you tried a draft, also say there why there is
none. The person cannot mark this image, because marks need a pair.

For several screens, list their attachment IDs in the approve choice's `attachmentIds`.

See the [pinned Before example](examples/create/pinned_before.json).
