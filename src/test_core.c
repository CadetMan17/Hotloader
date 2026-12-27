#define _GNU_SOURCE
#include <sys/mman.h>
#include <fcntl.h>
#include <unistd.h>
#include <stdlib.h>
#include "gmaunmount_core.h"
static int always(const void*p,size_t n){(void)p;(void)n;return 1;}
/* map a PE file at its preferred ImageBase so absolute pointers are valid without relocation */
static const uint8_t* map_pe(const char* path){
  FILE*f=fopen(path,"rb"); fseek(f,0,SEEK_END); long n=ftell(f); fseek(f,0,SEEK_SET);
  uint8_t*raw=malloc(n); fread(raw,1,n,f); fclose(f);
  uint32_t nt=gm_rd32(raw+0x3C); uint16_t magic=raw[nt+24]|(raw[nt+25]<<8);
  uint64_t ib = magic==0x20B ? gm_rd64(raw+nt+24+24) : gm_rd32(raw+nt+24+28);
  uint32_t isz=gm_rd32(raw+nt+24+56);
  void*m=mmap((void*)(uintptr_t)ib,isz,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANONYMOUS|MAP_FIXED_NOREPLACE,-1,0);
  if(m==MAP_FAILED||(uintptr_t)m!=(uintptr_t)ib){printf("mmap at preferred base failed\n");return NULL;}
  uint32_t hs=gm_rd32(raw+nt+24+60); memcpy(m,raw,hs);
  uint16_t ns=raw[nt+6]|(raw[nt+7]<<8), os=raw[nt+20]|(raw[nt+21]<<8);
  for(int i=0;i<ns;i++){const uint8_t*s=raw+nt+24+os+i*40; uint32_t va=gm_rd32(s+12),rs=gm_rd32(s+16),rp=gm_rd32(s+20);
    memcpy((uint8_t*)m+va,raw+rp,rs);}
  return m;
}
int main(int argc,char**argv){
  const uint8_t*img=map_pe(argv[1]); if(!img) return 2;
  GM_Engine e; char err[200]="";
  if(!gm_discover(&e,img,err,sizeof err)){printf("DISCOVER FAILED: %s\n",err);return 1;}
  printf("%d-bit OK: vtable=+0x%lx slots=%d unmount_slot=%d fn=+0x%lx\n",GM_PTRSZ*8,(unsigned long)(e.vtable-(uintptr_t)img),e.nslots,e.unmount_slot,(unsigned long)(e.unmount_fn-(uintptr_t)img));
  /* synthetic list test: build an Addon::FileSystem-like object with 2 nodes using the layout macros */
  uint8_t*obj=calloc(1,0x400), *head=calloc(1,0x100), *n1=calloc(1,0x100), *n2=calloc(1,0x100);
  uintptr_t H=(uintptr_t)head,N1=(uintptr_t)n1,N2=(uintptr_t)n2;
  memcpy(obj+GM_OFF_LIST,&H,GM_PTRSZ);
  memcpy(head,&N1,GM_PTRSZ); memcpy(n1,&N2,GM_PTRSZ); memcpy(n2,&H,GM_PTRSZ);
  uint64_t id1=1234567890ULL,id2=0; memcpy(n1+GM_NODE_ID,&id1,8); memcpy(n2+GM_NODE_ID,&id2,8);
  const char*nm1="C:\\gm\\cache\\workshop\\1234567890.gma"; size_t l1=strlen(nm1),cap1=l1+15; char*heap=strdup(nm1);
  memcpy(n1+GM_NODE_NAME,&heap,GM_PTRSZ); memcpy(n1+GM_NODE_NAME+16,&l1,GM_PTRSZ); memcpy(n1+GM_NODE_NAME+16+GM_PTRSZ,&cap1,GM_PTRSZ);
  const char*nm2="short.gma"; size_t l2=strlen(nm2),cap2=15; memcpy(n2+GM_NODE_NAME,nm2,l2+1); memcpy(n2+GM_NODE_NAME+16,&l2,GM_PTRSZ); memcpy(n2+GM_NODE_NAME+16+GM_PTRSZ,&cap2,GM_PTRSZ);
  e.instance=(uintptr_t)obj; GM_Node out[8];
  int n=gm_collect(&e,out,8,always);
  printf("synthetic list: n=%d  [0] id=%llu name=%s | [1] id=%llu name=%s\n",n,(unsigned long long)out[0].id,out[0].name,(unsigned long long)out[1].id,out[1].name);
  printf("path match cache/workshop/1234567890.gma -> %d ; other.gma -> %d ; SHORT.GMA -> %d\n",
    gm_path_match(out[0].name,"cache/workshop/1234567890.gma"),gm_path_match(out[0].name,"other.gma"),gm_path_match(out[1].name,"SHORT.GMA"));
  return 0;
}
