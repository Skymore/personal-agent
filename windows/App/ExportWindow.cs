using Microsoft.UI.Xaml.Controls;
using PersonalAgent.Core;
using Windows.Storage.Pickers;

namespace PersonalAgent;

sealed partial class MainWindow
{
    readonly Button export = new() { Content = "导出" };
    CancellationTokenSource? cancelExport;
    bool exporting => cancelExport != null;

    async Task ExportMeeting()
    {
        if (cancelExport != null) { cancelExport.Cancel(); Refresh(); return; }
        if (dialogOpen || quitting || Selected == null || library.Get(Selected.Id) is not { } meeting || meeting.Id == active?.Id) return;
        dialogOpen = true;
        try
        {
            var picker = new FileSavePicker
            {
                SuggestedFileName = string.Join("-", meeting.Title.Split(Path.GetInvalidFileNameChars())),
                SuggestedStartLocation = PickerLocationId.DocumentsLibrary
            };
            WinRT.Interop.InitializeWithWindow.Initialize(picker, WinRT.Interop.WindowNative.GetWindowHandle(this));
            if (!translations.ContainsKey(meeting.Id))
            {
                picker.FileTypeChoices.Add("Markdown 纪要与逐字稿", new[] { ".md" });
                picker.FileTypeChoices.Add("SRT 字幕", new[] { ".srt" });
                picker.FileTypeChoices.Add("WebVTT 字幕", new[] { ".vtt" });
            }
            if (HasMedia)
            {
                if (media.Audio)
                {
                    picker.FileTypeChoices.Add("MP3 混合音频", new[] { ".mp3" });
                    picker.FileTypeChoices.Add("M4A 混合音频", new[] { ".m4a" });
                }
                if (media.Video)
                    picker.FileTypeChoices.Add(media.Audio ? "MP4 录屏与混合音频" : "MP4 录屏", new[] { ".mp4" });
            }
            meeting = meeting with { Duration = media.Duration };
            var destination = await picker.PickSaveFileAsync();
            dialogOpen = false;
            if (destination == null || closed || quitting) return;
            var path = destination.Path;
            var folder = library.Folder(meeting.Id);
            cancelExport = new();
            var token = cancelExport.Token;
            export.Content = "取消导出";
            Refresh();
            var extension = Path.GetExtension(path).ToLowerInvariant();
            if (extension == ".mp4") await Task.Run(() => ScreenMovie.Export(folder, path, meeting.Duration, token));
            else
            {
                List<Cue> cues = extension is ".md" or ".srt" or ".vtt" ? await library.TranscriptAsync(meeting.Id, token) : [];
                await Task.Run(() => Export.Save(meeting, cues, folder, path, token));
            }
            if (!closed && capture == null) status.Text = "已导出 " + Path.GetFileName(path);
        }
        catch (OperationCanceledException) when (cancelExport?.IsCancellationRequested == true)
        {
            if (!closed && capture == null) status.Text = "已取消导出";
        }
        catch (Exception ex) { if (!closed) status.Text = "导出失败 · " + ex.Message; }
        finally
        {
            if (!exporting) dialogOpen = false;
            cancelExport?.Dispose();
            cancelExport = null;
            if (!closed) { export.Content = "导出"; Refresh(); }
            if (quitting && active == null && !stopping && draining.Count == 0 && !closed) Close();
        }
    }
}
