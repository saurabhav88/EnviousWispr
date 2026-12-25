---
title: "Uninstalling EnviousWispr"
description: "How to remove EnviousWispr and the files it leaves behind, or keep them for a later reinstall."
category: "getting-started"
section: "Basics"
order: 6
keywords: ["uninstall", "remove", "delete", "get rid of it", "clean up", "free up space", "leftover files", "models taking up space", "delete EnviousWispr", "remove models", "remove cohere", "cohere files", "where are the models", "reinstall", "start fresh", "Trash"]
related: ["model-downloads-and-management"]
updated: 2026-12-25
deflection: "show_but_always_send"
---
Removing EnviousWispr takes two parts: deleting the application, and deleting the support files it saved on your Mac. Deleting the application alone leaves your history, custom words, snippets, and downloaded models in place.

### Remove the app

1. **Quit the application.** Click the EnviousWispr icon in your menu bar and choose **Quit EnviousWispr**. This stops macOS holding the program files open.
2. **Move it to the Trash.** Open your Applications folder in Finder and drag EnviousWispr to the Trash.

### Delete your data, models and settings

The support files can add up to a few gigabytes. To clear them:

1. **Open the Go to Folder box.** In Finder, press **Shift+Cmd+G**.
2. **Delete the support folder.** Paste `~/Library/Application Support/EnviousWispr` into the box, press Enter, and move that folder to the Trash. It holds your dictation history, your EnviousMeet recordings and their audio, transcripts, notes and summaries, your custom words, your snippets, and models EnviousWispr downloaded: the speech models (Parakeet Ultra, Cohere Large, Cohere Small and Whisper), the Live Preview model, EG-1, EG-M, S1-mini, the speaker models EnviousMeet uses to tell voices apart, the model that spots your corrections, and the word-check models. Any recording that Escape Recovery was still holding for you sits in there too, and goes with it. If EnviousWispr used `~/EnviousWispr` as its fallback data folder, check it for remaining app data and models before deleting it.
3. **Delete the preferences file.** Press **Shift+Cmd+G** again, paste `~/Library/Preferences`, press Enter, and move `com.enviouswispr.app.plist` to the Trash. That file stores your settings.

### Remove the Cohere models

Cohere Large and Cohere Small are kept inside the support folder, in `Models/cohere-large-gguf` and `Models/cohere-small-gguf`, so deleting the support folder removes them. If EnviousWispr used its fallback folder, they are in the same place under `~/EnviousWispr`.

To remove a Cohere model and keep the app, remove it in EnviousWispr rather than in Finder:

1. **Open the model list.** Go to **Dictation Settings** > **Engine** and click **Change** under **SPEECH MODEL**, or **Choose** if the card says **No model in use**.
2. **Open Remove a model.** Click **Remove a model** at the bottom of the list.
3. **Remove it.** Click **Remove** beside Cohere Large or Cohere Small, then confirm. If dictation does not use that model, the box says how much space it frees. If dictation uses it, the box says how to get dictation working again.

You can download it again later. [Model Downloads and Management](/help/model-downloads-and-management/) has more on removing models.

### Remove an older Parakeet copy

Current versions keep Parakeet inside `~/Library/Application Support/EnviousWispr`, so deleting that folder removes it. If you installed Parakeet with an older version, a copy may also sit in a folder that other apps can share.

1. **Open the shared model folder.** Press **Shift+Cmd+G** in Finder and go to `~/Library/Application Support/FluidAudio/Models`.
2. **Delete only the Parakeet folder.** Move only the `parakeet-tdt-0.6b-v3` folder to the Trash. Anything else in that folder may belong to a different application, which would then have to download its files again. If another app on your Mac uses Parakeet, leave this folder alone.

### Remove an older WhisperKit copy

Older versions ran Whisper on WhisperKit, under the name All Languages, and some of them saved its model, about 1.6 GB, in a folder that other apps can share. EnviousWispr does not delete that folder for you, because another app may use the same files.

1. **Open the shared model folder.** Press **Shift+Cmd+G** in Finder and go to `~/Documents/huggingface/models/argmaxinc/whisperkit-coreml`. If the folder does not exist, there is nothing to remove.
2. **Delete only the old Whisper model.** Move only the `openai_whisper-large-v3-v20240930_turbo` folder to the Trash. Leave the other folders alone. If another app on your Mac uses WhisperKit, leave this folder alone too.

### Remove Ollama models

If you installed Ollama for text polish, those models belong to Ollama and are removed from there.

### Remove your API key or ChatGPT sign-in

If you added a personal key for OpenAI, Gemini, or Claude, it lives in your macOS Keychain rather than in the support folders.

If you cleared the field in EnviousWispr settings before uninstalling, the key is already gone. If the app is already deleted, open the macOS Keychain Access application, search for EnviousWispr, and delete every entry you find. There can be one entry for each provider.

Revoking the key in that company's own dashboard is worth doing either way.

If you signed in with ChatGPT, click **Sign out** on the OpenAI card in **AI Polish** before you uninstall. That deletes the saved sign-in. A record of which account you used, with its email address when OpenAI provided it, stays in the Keychain on your Mac. If the app is already deleted, you can also disconnect EnviousWispr in your ChatGPT settings.

### Keep your data if you might reinstall

If you plan to reinstall later, leave the support files in place. Reinstalling brings your history, custom words, snippets, models, and settings back on its own. Delete them first if you want to start fresh.

Once you move those files to the Trash and empty it, they are gone for good. Envious Labs cannot restore them, because we never had a copy.
