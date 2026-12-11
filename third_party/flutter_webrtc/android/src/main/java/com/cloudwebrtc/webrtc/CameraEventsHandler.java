package com.cloudwebrtc.webrtc;

import android.util.Log;

import com.cloudwebrtc.webrtc.video.LocalVideoTrack;

import org.webrtc.CameraEnumerator;
import org.webrtc.CameraVideoCapturer;

class CameraEventsHandler implements CameraVideoCapturer.CameraEventsHandler, LocalVideoTrack.FrontLens {
    // CubeChat: which lens is open, for mirroring the selfie at the source
    // (LocalVideoTrack). Set in onCameraOpening, which CameraCapturer calls on
    // its camera thread — the thread the frames arrive on — after the old
    // session has stopped and before the new one's first frame. So it turns
    // over exactly between the last frame of one lens and the first of the
    // other. See CUBECHAT_PATCH.md, "The selfie leaves as the sender sees it".
    private final CameraEnumerator enumerator;
    private volatile boolean front;

    CameraEventsHandler(CameraEnumerator enumerator) {
        this.enumerator = enumerator;
    }

    /** The lens the capturer was created on, before any opening is reported. */
    void startsOn(String cameraName) {
        front = enumerator.isFrontFacing(cameraName);
    }

    @Override
    public boolean isFront() {
        return front;
    }

    public enum CameraState {
        NEW,
        OPENING,
        OPENED,
        CLOSED,
        DISCONNECTED,
        ERROR,
        FREEZED
    }
    private final static String TAG = FlutterWebRTCPlugin.TAG;
    private CameraState state = CameraState.NEW;

    public void waitForCameraOpen() {
        Log.d(TAG, "CameraEventsHandler.waitForCameraOpen");
        while (state != CameraState.OPENED && state != CameraState.ERROR) {
            try {
                Thread.sleep(1);
            } catch (InterruptedException e) {
                e.printStackTrace();
            }
        }
    }

    public void waitForCameraClosed() {
        Log.d(TAG, "CameraEventsHandler.waitForCameraClosed");
        while (state != CameraState.CLOSED && state != CameraState.ERROR) {
            try {
                Thread.sleep(1);
            } catch (InterruptedException e) {
                e.printStackTrace();
            }
        }
    }

    // Camera error handler - invoked when camera can not be opened
    // or any camera exception happens on camera thread.
    @Override
    public void onCameraError(String errorDescription) {
        Log.d(TAG, String.format("CameraEventsHandler.onCameraError: errorDescription=%s", errorDescription));
        state = CameraState.ERROR;
    }

    // Called when camera is disconnected.
    @Override
    public void onCameraDisconnected() {
        Log.d(TAG, "CameraEventsHandler.onCameraDisconnected");
        state = CameraState.DISCONNECTED;
    }

    // Invoked when camera stops receiving frames
    @Override
    public void onCameraFreezed(String errorDescription) {
        Log.d(TAG, String.format("CameraEventsHandler.onCameraFreezed: errorDescription=%s", errorDescription));
        state = CameraState.FREEZED;
    }

    // Callback invoked when camera is opening.
    @Override
    public void onCameraOpening(String cameraName) {
        Log.d(TAG, String.format("CameraEventsHandler.onCameraOpening: cameraName=%s", cameraName));
        front = enumerator.isFrontFacing(cameraName);
        state = CameraState.OPENING;
    }

    // Callback invoked when first camera frame is available after camera is opened.
    @Override
    public void onFirstFrameAvailable() {
        Log.d(TAG, "CameraEventsHandler.onFirstFrameAvailable");
        state = CameraState.OPENED;
    }

    // Callback invoked when camera closed.
    @Override
    public void onCameraClosed() {
        Log.d(TAG, "CameraEventsHandler.onFirstFrameAvailable");
        state = CameraState.CLOSED;
    }
}
