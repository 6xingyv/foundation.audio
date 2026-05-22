use jni::objects::JClass;
use jni::sys::jobject;
use jni::JNIEnv;
use types::SharedEngineState;

use crate::engine;

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_getSharedStateBuffer<'a>(
    mut env: JNIEnv<'a>,
    _class: JClass,
) -> jobject {
    let state: &SharedEngineState = &*engine().shared_state();
    let ptr = state as *const SharedEngineState as *mut u8;
    let size = std::mem::size_of::<SharedEngineState>();
    match unsafe { env.new_direct_byte_buffer(ptr, size) } {
        Ok(buf) => buf.into_raw(),
        Err(_) => jni::objects::JObject::null().into_raw(),
    }
}
