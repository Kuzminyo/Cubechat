package com.cloudwebrtc.webrtc.video;

import android.graphics.Matrix;

import androidx.annotation.Nullable;

import com.cloudwebrtc.webrtc.LocalTrack;

import org.webrtc.TextureBufferImpl;
import org.webrtc.VideoFrame;
import org.webrtc.VideoProcessor;
import org.webrtc.VideoSink;
import org.webrtc.VideoTrack;

import java.util.ArrayList;
import java.util.List;

public class LocalVideoTrack extends LocalTrack implements VideoProcessor {
    public interface ExternalVideoFrameProcessing {
        /**
         * Process a video frame.
         * @param frame
         * @return The processed video frame.
         */
        public abstract VideoFrame onFrame(VideoFrame frame);
    }

    /** CubeChat: answers, on the camera thread, whether the open lens faces the user. */
    public interface FrontLens {
        boolean isFront();
    }

    public LocalVideoTrack(VideoTrack videoTrack) {
        super(videoTrack);
    }

    @Nullable private volatile FrontLens mirrorFront;

    /**
     * CubeChat: frames from the front lens leave mirrored, the way the sender's own
     * preview shows them, so both ends see one picture. Camera2Session un-mirrors
     * the front lens into the true view; the other side saw that while the sender
     * saw a mirror, and the call screen mirrored its preview by a flag that turned
     * over a second after the lens did. See CUBECHAT_PATCH.md, "The selfie leaves
     * as the sender sees it".
     */
    public void mirrorFrontLens(@Nullable FrontLens lens) {
        mirrorFront = lens;
    }

    /**
     * A mirrored copy of [frame] to release after use, or null to send it as it is.
     * Only the texture's sampling matrix changes — no pixel is copied. The screen's
     * horizontal is the buffer's width at rotation 0 and 180 and its height at 90
     * and 270 (the portrait-locked front lens is 270), so the flip follows it.
     */
    @Nullable
    private VideoFrame mirroredIfFront(VideoFrame frame) {
        final FrontLens lens = mirrorFront;
        if (lens == null || !lens.isFront()) return null;
        final VideoFrame.Buffer buffer = frame.getBuffer();
        if (!(buffer instanceof TextureBufferImpl)) return null;
        final int rotation = frame.getRotation();
        final Matrix flip = new Matrix();
        flip.preTranslate(0.5f, 0.5f);
        if (rotation % 180 == 0) {
            flip.preScale(-1f, 1f);
        } else {
            flip.preScale(1f, -1f);
        }
        flip.preTranslate(-0.5f, -0.5f);
        final VideoFrame.TextureBuffer flipped = ((TextureBufferImpl) buffer)
                .applyTransformMatrix(flip, buffer.getWidth(), buffer.getHeight());
        return new VideoFrame(flipped, rotation, frame.getTimestampNs());
    }

    List<ExternalVideoFrameProcessing> processors = new ArrayList<>();

    public void addProcessor(ExternalVideoFrameProcessing processor) {
        synchronized (processors) {
            processors.add(processor);
        }
    }

    public void removeProcessor(ExternalVideoFrameProcessing processor) {
        synchronized (processors) {
            processors.remove(processor);
        }
    }

    private VideoSink sink = null;

    @Override
    public void setSink(@Nullable VideoSink videoSink) {
        sink = videoSink;
    }

    @Override
    public void onCapturerStarted(boolean b) {}

    @Override
    public void onCapturerStopped() {}

    @Override
    public void onFrameCaptured(VideoFrame videoFrame) {
        if (sink != null) {
            // CubeChat: the mirror holds a reference on the texture; released
            // once the sink has it, as VideoSource does with its adapted frame.
            final VideoFrame mirrored = mirroredIfFront(videoFrame);
            if (mirrored != null) videoFrame = mirrored;
            synchronized (processors) {
                for (ExternalVideoFrameProcessing processor : processors) {
                    videoFrame = processor.onFrame(videoFrame);
                }
            }
            sink.onFrame(videoFrame);
            if (mirrored != null) mirrored.release();
        }
    }
}
