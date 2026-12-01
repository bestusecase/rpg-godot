using System;
using System.IO;
using System.Net.Http;
using System.Threading;
using Launcher.Core.Ports;

namespace Launcher.App
{
    // Streams an HTTPS download into a caller-supplied temporary file. The URL
    // and destination come from the validated manifest and the core; this
    // adapter never chooses a path or decides whether bytes are trustworthy.
    internal sealed class HttpPort : IHttpPort
    {
        private const int BufferSize = 80 * 1024;
        private static readonly HttpClient Client = new HttpClient();

        public string Describe()
        {
            return "HTTPS downloads: .NET HttpClient, streamed to a temporary file.";
        }

        public OperationOutcome Download(
            string url,
            string temporaryPath,
            IProgress<string> progress,
            CancellationToken cancellationToken)
        {
            try
            {
                using (HttpRequestMessage request = new HttpRequestMessage(HttpMethod.Get, url))
                {
                    using (HttpResponseMessage response = Client.SendAsync(
                        request, HttpCompletionOption.ResponseHeadersRead, cancellationToken)
                        .GetAwaiter().GetResult())
                    {
                        response.EnsureSuccessStatusCode();
                        using (Stream source = response.Content.ReadAsStreamAsync().GetAwaiter().GetResult())
                        using (FileStream target = new FileStream(
                            temporaryPath, FileMode.Create, FileAccess.Write,
                            FileShare.None, BufferSize, false))
                        {
                            long total = response.Content.Headers.ContentLength ?? -1;
                            byte[] buffer = new byte[BufferSize];
                            long received = 0;
                            int lastReported = -1;

                            while (true)
                            {
                                cancellationToken.ThrowIfCancellationRequested();
                                int read = source.Read(buffer, 0, buffer.Length);
                                if (read == 0)
                                {
                                    break;
                                }
                                target.Write(buffer, 0, read);
                                received += read;
                                if (total > 0 && progress != null)
                                {
                                    int percent = (int)(received * 100 / total);
                                    if (percent >= 0 && percent <= 100
                                        && percent != lastReported && percent % 10 == 0)
                                    {
                                        lastReported = percent;
                                        progress.Report("Downloading " + percent + "%");
                                    }
                                }
                            }
                            target.Flush(true);
                        }
                    }
                }

                if (progress != null)
                {
                    progress.Report("Download complete.");
                }
                return OperationOutcome.Success("Download complete.");
            }
            catch (OperationCanceledException)
            {
                return OperationOutcome.Cancellation("Download canceled.");
            }
            catch (Exception ex)
            {
                return OperationOutcome.Failure("Download failed: " + ex.Message);
            }
        }
    }
}
