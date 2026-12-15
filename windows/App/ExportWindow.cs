using Microsoft.UI.Xaml.Controls;
using PersonalAgent.Core;
using Windows.Storage.Pickers;

namespace PersonalAgent;

sealed partial class MainWindow
{
    readonly Button export = new();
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
                picker.FileTypeChoices.Add(Ui.T("Markdown 纪要与逐字稿", "Markdown summary and transcript"), new[] { ".md" });
                picker.FileTypeChoices.Add(Ui.T("SRT 字幕", "SRT subtitles"), new[] { ".srt" });
                picker.FileTypeChoices.Add(Ui.T("WebVTT 字幕", "WebVTT subtitles"), new[] { ".vtt" });
            }
            if (HasMedia)
            {
                if (media.Audio)
                {
                    picker.FileTypeChoices.Add(Ui.T("MP3 混合音频", "MP3 mixed audio"), new[] { ".mp3" });
                    picker.FileTypeChoices.Add(Ui.T("M4A 混合音频", "M4A mixed audio"), new[] { ".m4a" });
                }
                if (media.Video)
                    picker.FileTypeChoices.Add(media.Audio ? Ui.T("MP4 录屏与混合音频", "MP4 video and mixed audio") : Ui.T("MP4 录屏", "MP4 screen recording"), new[] { ".mp4" });
            }
            meeting = meeting with { Duration = media.Duration };
            var destination = await picker.PickSaveFileAsync();
            dialogOpen = false;
            if (destination == null || closed || quitting) return;
            var path = destination.Path;
            var folder = library.Folder(meeting.Id);
            cancelExport = new();
            var token = cancelExport.Token;
            export.Content = Ui.T("取消导出", "Cancel Export");
            Refresh();
            var extension = Path.GetExtension(path).ToLowerInvariant();
            if (extension == ".mp4") await Task.Run(() => ScreenMovie.Export(folder, path, meeting.Duration, token));
            else
            {
                List<Cue> cues = extension is ".md" or ".srt" or ".vtt" ? await library.TranscriptAsync(meeting.Id, token) : [];
                await Task.Run(() => Export.Save(meeting, cues, folder, path, token));
            }
            if (!closed && capture == null) status.Text = Ui.T("已导出 ", "Exported ") + Path.GetFileName(path);
        }
        catch (OperationCanceledException) when (cancelExport?.IsCancellationRequested == true)
        {
            if (!closed && capture == null) status.Text = Ui.T("已取消导出", "Export canceled");
        }
        catch (Exception ex) { if (!closed) status.Text = Ui.T("导出失败 · ", "Export failed · ") + ex.Message; }
        finally
        {
            if (!exporting) dialogOpen = false;
            cancelExport?.Dispose();
            cancelExport = null;
            if (!closed) { export.Content = Ui.T("导出", "Export"); Refresh(); }
            if (quitting && active == null && !stopping && draining.Count == 0 && !closed) Close();
        }
    }
}
