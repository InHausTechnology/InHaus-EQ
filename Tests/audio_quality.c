// clang -O2 -IInHausEQ/DSP Tests/audio_quality.c InHausEQ/DSP/eq_dsp.c -o /tmp/eq-test
#include "eq_dsp.h"
#include <math.h>
#include <stdio.h>
#include <string.h>
#include <pthread.h>
#include <assert.h>
#ifdef NDEBUG
#error This test requires assertions enabled
#endif

enum { N = 48000 };
static float x[N], l[N], r[N];
static void run(EQEngine *e, int n) {
    eq_process(e, x, x, 1, l, r, 1, n);
}
static void *publish(void *arg) {
    EQBand b = {EQ_PEAK, 1000, 0, 1, 1};
    for (int i=0; i<50000; ++i) {
        b.gainDB = i%25 - 12;
        eq_set_bands(arg, &b, 1, -i%6);
    }
    return NULL;
}
int main(void) {
    assert(eq_selftest()==7);
    EQEngine *e = eq_create(N);
    int failures = 0;
    for (int j=0; j<4; ++j) {
        double db = (double[]){-1.01,-.5,-.1,0}[j];
        for (int i=0;i<N;i++) x[i]=pow(10,db/20)*sin(2*M_PI*i/48);
        run(e,N);
        double xx=0,xy=0,err=0;
        for(int i=0;i<N;i++) { xx+=(double)x[i]*x[i]; xy+=(double)x[i]*l[i]; }
        for(int i=0;i<N;i++) err+=pow(l[i]-xy/xx*x[i],2);
        printf("%+.2f dBFS peak %.8f residual %.7f%%\n",db,l[12],100*sqrt(err*xx)/xy);
        failures += memcmp(x,l,sizeof x)!=0 || memcmp(x,r,sizeof x)!=0;
    }
    for(int i=0;i<N;i++) x[i]=.5*(cos(2*M_PI*i*19/48)+cos(2*M_PI*i*20/48));
    run(e,N);
    double spur=0;
    for(int i=0;i<N;i++) spur+=2*(l[i]-x[i])*cos(2*M_PI*i/4)/N;
    printf("12 kHz added spur %.2f dBFS\n",20*log10(fabs(spur)));
    failures += memcmp(x,l,sizeof x)!=0;
    for(int j=0;j<2;j++) {
        EQBand b={EQ_LOWSHELF, 100, 6, .707, 1};
        for(int i=0;i<N;i++) x[i]=.5*cos(2*M_PI*i*80/N);
        eq_set_bands(e,&b,j,0);
        run(e,N);
        float last=l[N-1];
        eq_set_bands(e,NULL,0,j?0:-12);
        run(e,N);
        double jump=fabs(last-l[0]), worst=jump;
        for(int i=1;i<N;i++) worst=fmax(worst,fabs(l[i]-l[i-1]));
        printf("%s boundary %.8f max step %.8f\n",j?"shelf off":"preamp -12",jump,worst);
        failures += worst>.015 || fabs(l[0]-last)>.015 || fabs(l[N-1]-x[N-1]*pow(10,j?0:-.6))>1e-6;
    }
    eq_set_master_gain_db(e,-6.0206f);
    run(e,N);
    assert(fabs(l[N-1]-.5*x[N-1])<1e-6);
    eq_set_master_gain_db(e,-INFINITY);
    run(e,N);
    assert(l[N-1]==0 && r[N-1]==0);
    eq_set_master_gain_db(e,0);
    eq_set_sample_rate(e,N);
    pthread_t writer;
    assert(!pthread_create(&writer,NULL,publish,e));
    for(int i=0;i<5000;i++) {
        run(e,64);
        for(int k=0;k<64;k++) assert(isfinite(l[k]) && fabs(l[k])<=1 && l[k]==r[k]);
    }
    pthread_join(writer,NULL);
    eq_set_bands(e,NULL,0,0);
    for(int i=0;i<3;i++) run(e,N);
    failures += memcmp(x,l,sizeof x)!=0;
    // An overload in one channel should attenuate both equally and recover.
    float stereo[] = {2, -.5f}, out[2];
    eq_process(e, stereo, stereo+1, 2, out, out+1, 2, 1);
    printf("linked overload: %.6f %.6f\n",out[0],out[1]);
    failures += out[0]!=1 || out[1]!=-.25f;
    for(int i=0;i<3;i++) run(e,N);
    failures += memcmp(x,l,sizeof x)!=0;
    // A mono output hears both channels, not just the right one.
    float both[] = {.5f, .25f}, mono;
    eq_process(e, both, both+1, 2, &mono, &mono, 1, 1);
    assert(mono == .375f);
    // 400% master with 200% on one app is a gain of 8.
    eq_set_master_gain_db(e, 20*log10f(8));
    for(int i=0;i<N;i++) x[i]=.01f;
    run(e,N);
    assert(fabs(l[N-1]-.08)<1e-5);
    eq_destroy(e);
#ifndef BASELINE
    EQBand boosts[]={{EQ_PEAK,1000,6,1.41,1},{EQ_PEAK,1000,3,1,1}};
    for (int i=0;i<4;i++) {
        double rate=(double[]){44100,48000,96000,192000}[i];
        float pre=eq_auto_preamp_db(boosts,2,0,rate);
        assert(fabs(pre+9)<1e-4);
        assert(eq_auto_preamp_db(boosts,2,-12,rate)==-12);
        assert(eq_auto_preamp_db(NULL,0,0,rate)==0);
        assert(eq_auto_preamp_db(NULL,0,6,rate)==0);
        e=eq_create(rate);
        eq_set_bands(e,boosts,2,pre);
        for(int j=0;j<N;j++) x[j]=.9*sin(2*M_PI*1000*j/rate);
        run(e,N);
        assert(fabs(l[N-1]-x[N-1])<1e-5);
        eq_set_bands(e,NULL,0,0);
        run(e,N);
        assert(!memcmp(x+N/2,l+N/2,sizeof x/2));
        eq_destroy(e);
    }
    puts("headroom and EQ off at 44.1/48/96/192 kHz passed");
#endif
    printf("quality failures: %d\n",failures);
    return failures!=0;
}
