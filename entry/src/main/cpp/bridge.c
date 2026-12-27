#include <napi/native_api.h>
#include <stdlib.h>
#include <stdint.h>

extern char *cr_call(int32_t op, int32_t fd, const unsigned char *data, size_t len);
extern void cr_free(char *ptr);

static napi_value Call(napi_env env, napi_callback_info info) {
    napi_value args[3], value;
    size_t count=3, size=0;
    int32_t op, fd;
    if (napi_get_cb_info(env,info,&count,args,NULL,NULL)!=napi_ok || count!=3 ||
        napi_get_value_int32(env,args[0],&op)!=napi_ok ||
        napi_get_value_int32(env,args[1],&fd)!=napi_ok ||
        napi_get_value_string_utf8(env,args[2],NULL,0,&size)!=napi_ok || size>32*1024*1024) {
        napi_throw_type_error(env,NULL,"Invalid core arguments");
        return NULL;
    }
    unsigned char *data=malloc(size+1);
    if (!data || napi_get_value_string_utf8(env,args[2],(char*)data,size+1,&size)!=napi_ok) {
        free(data);
        napi_throw_error(env,NULL,"Cannot read profile");
        return NULL;
    }
    char *result=cr_call(op,fd,data,size);
    free(data);
    napi_status status=napi_create_string_utf8(env,result,NAPI_AUTO_LENGTH,&value);
    cr_free(result);
    return status==napi_ok ? value : NULL;
}
static napi_value Init(napi_env env,napi_value exports) {
    napi_property_descriptor prop={"callCore",NULL,Call,NULL,NULL,NULL,napi_default,NULL};
    napi_define_properties(env,exports,1,&prop);
    return exports;
}
static napi_module mod={.nm_version=1,.nm_register_func=Init,.nm_modname="clashrust"};
__attribute__((constructor)) static void Register(void) {napi_module_register(&mod);}
