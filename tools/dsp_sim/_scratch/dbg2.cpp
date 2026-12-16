#define main howl_main
#include "../howl_sim.cpp"
#undef main
int main(){
 printf("== voice melody .25\n"); noLoop(false, Voice(.25f,.01,true));
 printf("== voice .03 vib3\n"); noLoop(false, Voice(.03f,.03,true));
 printf("== speech\n"); noLoop(false, Speech(.25f));
 printf("== def L+3\n"); closedLoop(defChain(false), {2500}, 3, 2);
 printf("== shift L+3\n"); closedLoop(defChain(true), {2500}, 3, 2);
 printf("== multi 2200/3100 L-2\n"); closedLoop(defChain(false), {2200,3100}, -2, 2);
 printf("== multi 2200/3100 L-1\n"); closedLoop(defChain(false), {2200,3100}, -1, 2);
 return 0; }
